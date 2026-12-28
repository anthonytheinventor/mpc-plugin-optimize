#!/usr/bin/env python3
"""order.py <block.txt> [options]: puts one block of arm32 assembly in the order a Cortex-A17 gets
through quickest, gives out the d registers, checks the result, and prints it as a C macro for an
asm statement. The search is order.cpp, which this builds with zig on first use. Read assembly.md first.

  --seconds N     how long to search (default 60; a block of 1000 instructions may need 200; 0 only prints the
                  model's cycles for the block as written)
  --registers N   how many d registers the order may use at once (default 31)
  --reload N      load a value from memory again when its next use is more than N lines away, in place
                  of keeping it in a register (default 30; 0 = never)
  --places N      the model's places for waiting NEON instructions (default 5, see assembly.md)
  --seed N        another random start (default 1)
  --name NAME     the macro's name (default: the file's name in capitals)
  -o FILE         write the macro there (default: standard output)

THE BLOCK. One instruction a line, ; starts a comment. Values are named, one name per d register:
    vldr x, [$s, #8]
    vmla.f32 sum, x, k[0]        ; [0] or [1]: one lane
    vmov $t0, $t1, i             ; $name is the asm statement's operand %[name]
    add $t0, $table, $t0, lsl #3
    vldr row, [$t0]
    vstr sum, [$s, #8]
Straight code that keeps its state in memory: no value comes in or goes out in a d register, and only
d registers are used. q registers, post-increment, vldm and vstm are refused: write single vldr and vstr.
A copy (vmov a, b) of a value that nobody reads afterwards is taken out: write copies freely.
vdiv and vsqrt work on one lane and set only that lane of a new value:
    vdiv.f32 q[0], n[1], d[1]    ; q[1] is not set
    vdiv.f32 r[0], n[0], d[0]
    vtrn.32 q, r                 ; q is now (q[0], r[0]); r is two lanes nobody should read
Directives:
    @exit ne 9           leave the block: bne 9f. Nothing in a d register is there afterwards.
    @apart s out table   these pointers never overlap. Without it, a store stays in its place
                         between all loads and stores through other pointers.
    @scratch t0 t1       core registers that nothing reads after the block or after a way out
Stores never move across an @exit, so the code that takes over finds memory as the written order left
it. Loads may move above one: every address must be safe to read whether or not the block is left.

THE CHECK. After the search the finished text is read again and followed value by value: every store,
every way out and every core register must get the result of the same calculation as in the block as
written, or nothing is printed. It proves the order and the registers, given the directives. It cannot
know whether the block itself is right: compare it with the C++ (assembly.md).
"""
import argparse, hashlib, os, re, subprocess, sys, tempfile, zlib
from collections import Counter

# kinds as in order.cpp
CORE, FLOAT, BITS, LOAD, STORE, TOCORE, DIVIDE = range(7)
FLOATS = dict(vadd=5, vsub=5, vmax=5, vmin=5, vcvt=5, vrecpe=5, vrsqrte=5, vcgt=5, vcge=5, vclt=5, vcle=5, vceq=5,
              vacgt=5, vacge=5, vabd=5, vpadd=5, vpmax=5, vpmin=5, vmul=4, vrecps=8, vrsqrts=8,
              vmla=8, vmls=8, vfma=8, vfms=8)
WHOLE = dict(vadd=3, vsub=3, vpadd=3, vmax=4, vmin=4, vpmax=4, vpmin=4, vtst=4, vcgt=4, vcge=4, vclt=4, vcle=4, vceq=4, vmul=5, vmla=8, vmls=8)   # integer lanes
BITOPS = dict(vabs=3, vneg=3, vand=3, vorr=3, veor=3, vbic=3, vorn=3, vmvn=3, vmov=3, vdup=3, vbsl=3, vbit=3, vbif=3, vext=3, vrev64=3,
              vtrn=3, vuzp=3, vzip=3, vswp=3, vshl=3, vshr=3, vsra=4, vsli=3, vsri=3)
SUMS = ('vmla', 'vmls', 'vfma', 'vfms')
KEEPS = ('vbsl', 'vbit', 'vbif', 'vsra', 'vsli', 'vsri')           # read what they write
SWAPS = ('vtrn', 'vuzp', 'vzip', 'vswp')                             # read and write both
LANEOPS = dict(vdiv=18, vsqrt=17)                                     # VFP, one lane: the divider takes one at a time
TWO = ('vabs', 'vneg', 'vmvn', 'vmov', 'vdup', 'vrev64', 'vcvt', 'vrecpe', 'vrsqrte')
CORES = ('add', 'adds', 'sub', 'subs', 'rsb', 'and', 'ands', 'orr', 'orrs', 'eor', 'eors', 'bic', 'bics', 'lsl', 'lsr', 'asr', 'mov', 'movs', 'mvn')
TESTS = ('cmp', 'cmn', 'tst', 'teq')


class Bad(Exception): pass


class Ins:
    """One line: what it reads and writes. d values are ('d', name), core registers ('c', name)."""
    def __init__(self, text, line):
        self.text, self.line, self.exit = text, line, None
        self.kind, self.latency, self.sum = CORE, 1, 0
        self.reads, self.writes, self.total = [], [], None   # total: the running sum of a multiply-add
        self.lanes = set()                                   # values read one lane at a time
        self.lanew = False                                   # sets one lane of a new value (LANEOPS)
        self.load = self.store = None                        # (pointer, offset, bytes)
        self.decode()

    def fail(self, why): raise Bad('line %d: %s: %s' % (self.line, why, self.text))

    def operand(self, o):
        """a d value or a core register, or None for a constant or a shift"""
        if o.startswith('$'): return ('c', o[1:])
        if o.startswith('#') or re.match(r'^(lsl|lsr|asr|ror)\b', o): return None
        m = re.match(r'^([A-Za-z_]\w*)(\[[01]\])?$', o)
        if not m: self.fail('cannot read the operand %s' % o)
        if re.match(r'^(q|s|r)\d+$|^(sp|lr|pc)$', m[1]): self.fail('%s: name values, and use $name for core registers' % m[1])
        if m[2]: self.lanes.add(('d', m[1]))
        return ('d', m[1])

    def decode(self):
        op, _, rest = self.text.partition(' ')
        self.op, base = op, op.split('.')[0]
        self.base = base
        if op == '@exit':
            w = rest.split()
            if len(w) != 2: self.fail('@exit needs a condition and a label')
            self.exit = w; self.reads = [('c', 'flags')]; return
        self.ops = ops = [o.strip() for o in re.split(r',(?![^\[]*\])', rest)]
        if base in ('vldr', 'vstr', 'ldr', 'str'):
            m = re.match(r'^\[\$(\w+)(?:, *#(-?\d+))?\]$', ops[1]) if len(ops) == 2 else None
            if not m: self.fail('an address must be [$pointer, #offset]')
            what, at = self.operand(ops[0]), (m[1], int(m[2] or 0), 8 if base[0] == 'v' else 4)
            if what is None or (what[0] == 'd') != (base[0] == 'v'): self.fail('wrong kind of register')
            if self.lanes: self.fail('whole d registers only')
            self.reads = [('c', m[1])]
            if base in ('vldr', 'ldr'): self.kind, self.latency, self.load = LOAD, 6 if base == 'vldr' else 4, at; self.writes = [what]
            else: self.kind, self.store = STORE, at; self.reads.append(what)
            return
        o = [self.operand(x) for x in ops]
        named = [x for x in o if x]
        if base in CORES or base in TESTS:
            if any(x[0] == 'd' for x in named): self.fail('a core instruction with a d value')
            for x in ops:   # a shift by a register
                m = re.match(r'^(?:lsl|lsr|asr|ror) +\$(\w+)$', x)
                if m: named.append(('c', m[1]))
            if base in TESTS: self.reads, self.writes = named, [('c', 'flags')]
            else:
                if len(ops) < (2 if base in ('mov', 'movs', 'mvn') else 3): self.fail('write all the operands')
                self.reads, self.writes = named[1:], [named[0]] + ([('c', 'flags')] if base in ('adds', 'subs', 'ands', 'orrs', 'eors', 'bics', 'movs') else [])
            return
        if base == 'vmov' and named and named[0][0] == 'c':
            if any(x[0] == 'd' for x in named[:-1]) or named[-1][0] != 'd': self.fail('cannot read this move')
            self.kind, self.latency = TOCORE, 5; self.reads, self.writes = [named[-1]], named[:-1]; return
        if base in SWAPS:
            if len(named) != 2 or named[0] == named[1] or self.lanes: self.fail('two different values are needed')
            self.kind, self.latency = BITS, BITOPS[base]; self.reads = list(named); self.writes = list(named); return
        if base in LANEOPS:
            if op != base + '.f32' or len(ops) != (3 if base == 'vdiv' else 2) or not all(x.endswith(']') for x in ops) or len(named) != len(ops):
                self.fail('one lane of each, e.g. vdiv.f32 q[0], n[1], d[1]')
            self.kind, self.latency, self.lanew = DIVIDE, LANEOPS[base], True
            self.reads, self.writes = named[1:], [named[0]]; return
        isfloat = '.f32' in op and base in FLOATS
        table = FLOATS if isfloat else BITOPS if base in BITOPS else WHOLE if re.search(r'\.[iusp]?(8|16|32)$', op) else {}
        if base not in table: self.fail('unknown instruction (add it to the tables in order.py, with its latency)')
        if re.search(r'\.f64|\.[iu]?64$', op) and base not in BITOPS: self.fail('no double math')
        if not named or named[0][0] != 'd' or ops[0].endswith(']'): self.fail('the result must be a whole d value')
        self.kind, self.latency = (FLOAT if isfloat else BITS), table[base]
        self.sum = 2 if base in SUMS and isfloat else 1 if base == 'vmul' and isfloat else 0
        self.reads, self.writes = named[1:], [named[0]]
        if base in SUMS: self.total = named[0]
        elif base in KEEPS or (base in ('vorr', 'vbic') and len(ops) == 2): self.reads.append(named[0])
        elif base not in TWO and len(ops) < 3: self.fail('write all the operands')

    def needs(self): return self.reads + ([self.total] if self.total else [])


def read(text):
    block, apart, scratch = [], set(), set()
    for n, raw in enumerate(text.split('\n'), 1):
        l = ' '.join(raw.partition(';')[0].split())
        if not l: continue
        if l.startswith('@apart '): apart |= set(x.lstrip('$') for x in l.split()[1:]); continue
        if l.startswith('@scratch '): scratch |= set(x.lstrip('$') for x in l.split()[1:]); continue
        if l[0] == '@' and not l.startswith('@exit '): raise Bad('line %d: unknown directive: %s' % (n, l))
        block.append(Ins(l, n))
    if not block: raise Bad('no instructions')
    have, moved = set(), set(w[1] for i in block for w in i.writes if w[0] == 'c')
    half = {}                                # values with one lane set (by vdiv or vsqrt): which lane
    for i in block:
        for r in i.needs():
            if r[0] == 'd' and r not in have: i.fail('%s is read before it is set' % r[1])
        for j, o in enumerate([] if i.exit else i.ops):
            m = re.match(r'^([A-Za-z_]\w*)(?:\[([01])\])?$', o); x = m and ('d', m[1])
            if not x or x not in half or (j == 0 and not i.lanew and x not in i.needs()): continue
            if j == 0 and i.lanew: i.fail('%s already has a lane set: give each result its own name, and join two with vtrn.32' % m[1])
            if i.op != 'vtrn.32' and m[2] != str(half[x]): i.fail('lane %d of %s is not set' % (1 - half[x], m[1]))
        for x in i.writes: half.pop(x, None)
        if i.lanew: half[i.writes[0]] = int(i.ops[0][-2])
        have |= set(i.writes)
    return block, apart, scratch, moved


def overlap(a, b, apart, moved):
    """can these two places in memory be the same?"""
    if a[0] == b[0] and a[0] not in moved: return a[1] < b[1] + b[2] and b[1] < a[1] + a[2]
    return a[0] == b[0] or not (a[0] in apart and b[0] in apart)


def reload(block, gap, apart, moved):
    """values from memory are loaded again before a use far from the last one"""
    changes = Counter(w for i in block for w in i.writes)
    home, last, now, out, n = {}, {}, {}, [], 0
    for k, i in enumerate(block):
        text = i.text
        for r in sorted(set(i.needs())):
            if r not in home: continue
            load, born = home[r]
            if k - last[r] > gap and not any(q.store and overlap(q.store, load.load, apart, moved) for q in block[born:k]):
                n += 1; now[r] = '%s__%d' % (r[1], n)
                out.append(Ins('vldr %s, %s' % (now[r], load.ops[1]), i.line))
            last[r] = k
            if now[r] != r[1]:
                op, _, rest = text.partition(' ')
                text = op + ' ' + re.sub(r'(?<![\w$#.])%s(?!\w)' % re.escape(r[1]), now[r], rest)
        out.append(Ins(text, i.line))
        # (a value that is changed later, or loaded through a pointer that moves, stays as it is)
        if i.base == 'vldr' and changes[i.writes[0]] == 1 and i.load[0] not in moved:
            home[i.writes[0]] = (i, k); last[i.writes[0]] = k; now[i.writes[0]] = i.writes[0][1]
    # the first load of a value that is always loaded again has nothing left to do
    used = set(r for i in out for r in i.needs())
    return [i for i in out if not (i.base == 'vldr' and i.writes[0] not in used)]


def versions(block):
    """a name that is set again gets a new value. Returns per instruction the values read, the sum read and the values written"""
    cur, n, out = {}, 0, []
    for i in block:
        r = [cur.get(x, x) for x in i.reads]; s = [cur[i.total]] if i.total else []
        w = []
        for x in i.writes:
            if x[0] == 'c': w.append(x); continue
            if x not in i.needs(): n += 1; cur[x] = ('d', '%s~%d' % (x[1], n))   # else it changes where it is
            w.append(cur[x])
        out.append((r, s, w))
    return out


def copies(block, ver):
    """takes out each copy (vmov a, b) of a value that nobody reads afterwards: a then names that value"""
    alias, last = {}, {}
    find = lambda v: find(alias[v]) if v in alias else v
    for k, (r, s, _) in enumerate(ver):
        for x in r + s: last[x] = k
    reach = dict(last)                       # the last read of a value and of all its copies so far
    keep = []
    for k, (i, (r, s, w)) in enumerate(zip(block, ver)):
        if (i.op == 'vmov' and len(i.ops) == 2 and i.kind == BITS and i.reads and i.reads[0][0] == 'd'
                and '[' not in i.ops[1] and not i.lanes):
            src, dst = find(r[0]), w[0]
            if reach.get(src, -1) <= k:
                if dst != src: alias[dst] = src; reach[src] = max(k, reach.get(dst, -1))
                continue
        keep.append(k)
    fix = lambda v: [find(x) for x in v]
    return [block[k] for k in keep], [tuple(fix(x) for x in ver[k]) for k in keep], len(block) - len(keep)


def edges(block, ver, apart, scratch, moved):
    E, made, used, stores, loads, out, cores = set(), {}, {}, [], [], None, []
    for k, (i, (r, s, w)) in enumerate(zip(block, ver)):
        for x in r + s:
            if x in made: E.add((made[x], k))
        for x in w:
            E |= set((q, k) for q in used.get(x, ()) if q != k)
            if x in made and made[x] != k: E.add((made[x], k))
        for x in w: made[x] = k; used[x] = []
        for x in r + s: used.setdefault(x, []).append(k)
        if i.load: E |= set((q, k) for q, a in stores if overlap(a, i.load, apart, moved)); loads.append((k, i.load))
        if i.store: E |= set((q, k) for q, a in stores + loads if overlap(a, i.store, apart, moved))
        shown = i.store or any(x[0] == 'c' and x[1] not in scratch and x[1] != 'flags' for x in w)   # what the code outside can see
        if shown and out is not None: E.add((out, k))
        if i.store: stores.append((k, i.store))
        if shown: cores.append(k)
        if i.exit:
            E |= set((q, k) for q in cores)
            if out is not None: E.add((out, k))
            out = k
    return set(e for e in E if e[0] != e[1])


def problem(block, ver, E):
    ids, cells, L = {}, {}, []
    num = lambda x: ids.setdefault(x, len(ids))
    nums = lambda v: ' '.join([str(len(v))] + [str(num(x)) for x in v])
    isd = lambda v: sorted(set(x for x in v if x[0] == 'd'))
    for i, (r, s, w) in zip(block, ver):
        cell = lambda a: cells.setdefault(a[:2], len(cells)) if a else -1
        L.append(' '.join(map(str, [i.kind, i.latency, i.sum, nums(r), nums(s), nums(w), cell(i.load), cell(i.store), nums(isd(r + s)), nums(isd(w))])))
    return '%d %d %d\n' % (len(block), len(ids), len(cells)) + '\n'.join(L) + '\n%d\n' % len(E) + '\n'.join('%d %d' % e for e in sorted(E)) + '\n'


def tool():
    here = os.path.dirname(os.path.abspath(__file__)); src = os.path.join(here, 'order.cpp')
    exe = os.path.join(tempfile.gettempdir(), 'mpc-opt-order-%08x' % zlib.crc32(open(src, 'rb').read()))
    if not os.path.exists(exe):
        part = '%s.%d' % (exe, os.getpid())
        r = subprocess.run(os.environ.get('ZIG', 'zig').split() + ['c++', '-O3', '-std=c++17', '-pthread', src, '-o', part])
        if r.returncode: raise Bad('could not build order.cpp')
        os.replace(part, exe)
    return exe


def registers(block, ver, order):
    """d registers in one pass over the finished order. A value read by lane needs d0 to d15"""
    low = set(v for i, (r, s, _) in zip(block, ver) for x, v in zip(i.needs(), r + s) if x in i.lanes)
    low |= set(v for i, (_, _, w) in zip(block, ver) if i.lanew for v in w)    # a lane written is an s register
    last = {}
    for t, k in enumerate(order):
        for x in sum(ver[k], []): last[x] = t
    reg, free, out, moves, top = {}, set(range(32)), [], 0, 0
    for t, k in enumerate(order):
        i, (r, s, w) = block[k], ver[k]
        before = {x: v for x, v in zip(i.needs(), r + s) if x[0] == 'd'}
        new = [v for x, v in zip(i.writes, w) if v[0] == 'd' and v not in reg]
        dying = [v for v in set(before.values()) if last[v] <= t]
        spare = set(reg[v] for v in dying)             # the result may take the place of a value that ends here
        places = {}
        for v in new:
            c = [q for q in free | spare if q < 16] if v in low else ([q for q in free | spare if q > 15] or list(free | spare))
            if not c and v in low:                       # move another value up, out of d0 to d15
                up = [q for q in free if q > 15]
                can = [y for y in reg if reg[y] < 16 and y not in low and y not in dying]
                if not up or not can: return None
                y = max(can, key=lambda y: last[y]); c = [reg[y]]
                out.append('vmov d%d, d%d' % (up[0], reg[y])); free.discard(up[0]); reg[y] = up[0]; moves += 1; free.add(c[0])
            if not c: return None
            q = min(c); free.discard(q); spare.discard(q); places[v] = q
        where = {x[1]: reg[v] for x, v in before.items()}
        target = {x[1]: places.get(v, reg.get(v)) for x, v in zip(i.writes, w) if x[0] == 'd'}
        if i.exit: out.append(i.text)
        else:
            o = []
            for j, p in enumerate(i.ops):
                m = re.match(r'^([A-Za-z_]\w*)(\[[01]\])?$', p)
                if not m: o.append(p); continue
                at = target if m[1] in target and (j == 0 or i.base in SWAPS) else where
                o.append('d%d%s' % (at[m[1]], m[2] or ''))
            out.append(i.op + ' ' + ', '.join(o))
        for v in dying:
            if reg[v] not in places.values(): free.add(reg[v])
            del reg[v]
        reg.update(places)
        top = max(top, 32 - len(free))
        for v in places:
            if last[v] <= t: free.add(reg.pop(v))
    return out, top, moves


def held(block, ver):
    """how many values the block has worked out itself (not loaded) are waiting to be read, at most"""
    made, last, loaded = {}, {}, set()
    for t, (i, (r, s, w)) in enumerate(zip(block, ver)):
        for x in r + s: last[x] = t
        for x in w:
            if x[0] == 'd': made.setdefault(x, t); (loaded.add if i.load else loaded.discard)(x)
    return max(sum(made[x] <= t < last.get(x, t) for x in made if x not in loaded) for t in range(len(block)))


def meaning(block, apart, scratch, moved):
    """what the block does, as calculations on the memory and operands it started with"""
    seen = {}
    val = lambda *x: seen.setdefault(x, len(seen))
    env, stores, exits = {}, [], []
    get = lambda x: env.get(x) if x in env else val('given', x)
    core = lambda: tuple(sorted((x[1], v) for x, v in env.items() if x[0] == 'c' and x[1] not in scratch and x[1] != 'flags'))
    for i in block:
        if i.exit: exits.append((tuple(i.exit), get(('c', 'flags')), tuple(sorted(s[1] for s in stores)), core())); continue
        shape = tuple(o if not re.match(r'^[$A-Za-z_]', o) or re.match(r'^(lsl|lsr|asr|ror)\b', o) else '[%s' % o.partition('[')[2] if '[' in o and o[0] != '[' else '?' for o in i.ops)
        if i.load or i.store:
            at = i.load or i.store
            # the stores it may meet (each already says which ones came before it, so their own order does not matter)
            prior = tuple(sorted(s[1] for s in stores if overlap(s[0], at, apart, moved)))
            if i.load: env[i.writes[0]] = val('load', get(('c', at[0])), at[1], at[2], prior)
            else: stores.append((at, val('store', get(('c', at[0])), at[1], at[2], get(i.reads[1]), prior)))
            continue
        if i.op == 'vmov' and len(i.ops) == 2 and i.kind == BITS and i.reads and i.reads[0][0] == 'd' and '[' not in i.ops[1]:
            env[i.writes[0]] = get(i.reads[0]); continue
        node = (i.op, shape, tuple(get(x) for x in i.needs()))
        new = [val(node, j) for j in range(len(i.writes))]
        for x, v in zip(i.writes, new): env[x] = v
    # numbers differ between two runs of this function, so spell the calculations out
    back = {v: k for k, v in seen.items()}
    digest = {}
    def spell(x):
        if isinstance(x, tuple): return '(' + ','.join(spell(y) for y in x) + ')'
        return repr(x)
    for v in sorted(back):     # a calculation's parts always have smaller numbers
        k = back[v]
        if k[0] == 'given': s = spell(k)
        elif k[0] == 'load': s = 'load' + spell((digest[k[1]], k[2], k[3], tuple(sorted(digest[q] for q in k[4]))))
        elif k[0] == 'store': s = 'store' + spell((digest[k[1]], k[2], k[3], digest[k[4]], tuple(sorted(digest[q] for q in k[5]))))
        else: s = spell((k[0][0], k[0][1], tuple(digest[q] for q in k[0][2]), k[1]))
        digest[v] = hashlib.sha256(s.encode()).hexdigest()
    show = lambda st, co: (sorted(digest[v] for v in st), [(n, digest[v]) for n, v in co])
    return [(e[0], digest[e[1]], show(e[2], e[3])) for e in exits] + [show([s[1] for s in stores], core())]


def main():
    p = argparse.ArgumentParser(usage=__doc__, add_help=False)
    p.add_argument('file', nargs='?'); p.add_argument('-h', '--help', action='store_true')
    for n, d in (('seconds', 60), ('registers', 31), ('reload', 30), ('places', 5), ('seed', 1)): p.add_argument('--' + n, type=int, default=d)
    p.add_argument('--name'); p.add_argument('-o', dest='out')
    a = p.parse_args()
    if a.help or not a.file: print(__doc__); return 0 if a.help else 2
    if not 1 <= a.registers <= 32: raise Bad('--registers must be 1 to 32')
    say = lambda *x: print(*x, file=sys.stderr, flush=True)
    written, apart, scratch, moved = read(open(a.file, encoding='utf-8').read())
    want = meaning(written, apart, scratch, moved)
    exe = tool()
    def search(block, ver, seconds):
        E = edges(block, ver, apart, scratch, moved)
        r = subprocess.run([exe, str(a.seed), str(seconds), str(a.registers), str(a.places)], input=problem(block, ver, E), capture_output=True, text=True)
        if r.returncode: raise Bad('the search failed')
        return ver, r.stderr.strip().split('\n'), [list(map(int, l.split())) for l in r.stdout.split('\n') if l.strip()]
    ver, notes, _ = search(written, versions(written), 0)
    say('%d instructions as written. The model says %s' % (sum(not i.exit for i in written), notes[0].replace('as given: ', '')))
    if a.seconds <= 0: return 0
    block = reload(written, a.reload, apart, moved) if a.reload > 0 else written
    block, ver, n = copies(block, versions(block))
    if n: say('%d copies of values nobody reads afterwards taken out' % n)
    say('searching for %d seconds' % a.seconds)
    ver, notes, orders = search(block, ver, a.seconds)
    if not orders:
        n = held(block, ver)
        raise Bad('no order found for %d d registers. As written, the block holds up to %d values it has worked out itself. ' % (a.registers, n) +
                  ('Try more --seconds; if that does not help, store results sooner and work things out later (assembly.md). --reload only helps with values from memory'
                   if n >= a.registers else 'Try more --seconds, a smaller --reload, or a smaller block'))
    for order in orders:
        got = registers(block, ver, order)
        if got: break
    else: raise Bad('the order fits, but values read by lane need more of d0 to d15 than there are: try --registers %d' % (a.registers - 1))
    lines, top, moves = got
    try: same = meaning([Ins(l, k + 1) for k, l in enumerate(lines)], apart, scratch, moved) == want
    except Bad as e: raise Bad('the finished block cannot be read back (%s)' % e)
    if not same: raise Bad('CHECK FAILED: the finished block does not do what the written one does. This is a fault in order.py: do not use the result')
    say('%s' % notes[-1].replace('found:    ', 'found an order: the model says '))
    say('%d instructions, %d d registers, %d moves between them. Checked: the same calculations' % (sum(l[0] != '@' for l in lines), top, moves))
    name = a.name or re.sub(r'\W', '_', os.path.splitext(os.path.basename(a.file))[0]).upper()
    o = ['/* %s: made by order.py from %s. Change that file, not this. */' % (name, os.path.basename(a.file)), '#define %s \\' % name]
    for l in lines:
        if l[0] == '@': l = 'b%s %sf' % tuple(l.split()[1:])
        elif l.split('.')[0] in LANEOPS: l = re.sub(r'\bd(\d+)\[([01])\]', lambda m: 's%d' % (2 * int(m[1]) + int(m[2])), l)
        o.append('    "%s\\n" \\' % re.sub(r'\$(\w+)', r'%[\1]', l))
    o[-1] = o[-1][:-2]
    text = '\n'.join(o) + '\n'
    if a.out: open(a.out, 'w', encoding='utf-8', newline='\n').write(text); say('wrote', a.out)
    else: sys.stdout.write(text)
    return 0


if __name__ == '__main__':
    try: sys.exit(main())
    except (Bad, OSError) as e: print(e, file=sys.stderr); sys.exit(1)
