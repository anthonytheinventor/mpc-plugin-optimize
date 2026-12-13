#!/bin/bash
# cycles.sh <device-ip> <drive-mpc> [k] [blocks]
#
# Says where the processor's time goes on an MPC, in cycles. profile.sh counts instructions under the
# emulator, which cannot see one that waits; this reads the processor's own counters while the plugin
# runs. Use it when a change lowered the count and not the time, or to choose what to work on when the
# counts hold no more waste. It prints:
#   - cycles and instructions per frame, instructions per cycle, mispredicted branches and cache misses.
#     Few misses and mispredicts with few instructions per cycle mean results are being waited for.
#   - the functions with the most cycles
#   - the stretches of code with the most cycles, for a plugin whose work sits in one large function
# and writes <OUT>/cycles.lst: the assembly of the costly functions with each instruction's share. The
# processor is often caught an instruction or two after the one that waited.
#   drive-mpc   the program count.sh leaves as <out-dir>/drive-mpc, with drive-mpc.so beside it. The
#               plugin runs as it is; only the host around it is built again, from cycles.cpp.
#   k           parameters set to random values before each block (default 0 = steady state)
#   blocks      blocks per run (default 4000). The first 200 and the plugin's start-up are left out.
# Only the thread that calls the plugin is measured, without the kernel's own work, so the total is a
# little below the time devtime.sh gives. It runs twice, once for the totals and once for the places.
# MPC_OPT_EVENTS, MPC_OPT_SILENT, MPC_OPT_INPUT, MPC_OPT_MARK, MPC_OPT_SKIP, MPC_OPT_FZ,
# MPC_OPT_INPLACE and MPC_OPT_BLOCK work as in devtime.sh, and so do OUT, DEV_CPUMASK and DEV_DATA.
# The programs go to a new folder under /tmp on the MPC, which is deleted afterwards. Nothing is
# installed, no setting is changed and the MPC app keeps running. Get the owner's agreement first.
# Needs: zig, nm, c++filt, ssh, scp, and llvm-objdump or arm-linux-gnueabihf-objdump for the stretches and
# the listing; an MPC with developer mode on. Linux or WSL.
set -euo pipefail
[ $# -ge 2 ] || { sed -n '2,25p' "$0"; exit 2; }
IP=$1; PROGRAM=$2; K=${3:-0}; BLOCKS=${4:-4000}
OUT=${OUT:-mpc-opt-out}; MASK=${DEV_CPUMASK:-4}; N=${MPC_OPT_BLOCK:-128}
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/mpclib.sh"
[ -f "$PROGRAM" ] && is_pair "$PROGRAM" && [ -f "$PROGRAM.so" ] || { echo "give it the drive-mpc that count.sh left, with drive-mpc.so beside it"; exit 2; }
mkdir -p "$OUT"
TMP=$(mktemp -d); D=
clean() { rm -rf "$TMP"; [ -z "$D" ] || ssh "${OPTS[@]}" "root@$IP" "rm -rf '$D'" || true; }
trap clean EXIT
LIBNAME=$(basename "$PROGRAM").so
cp "$PROGRAM.so" "$TMP/$LIBNAME"
${ZIG:-zig} c++ -O2 -std=c++17 -pthread -target arm-linux-gnueabihf.2.31 -mcpu=cortex_a17 -I"$HERE" "$HERE/cycles.cpp" "$TMP/$LIBNAME" \
  '-Wl,-rpath,$ORIGIN' -o "$TMP/cycles-mpc" || { echo "could not build cycles.cpp"; exit 1; }
OPTS=(-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR
      -o "UserKnownHostsFile=$OUT/known_hosts")
ARCH=$(ssh "${OPTS[@]}" "root@$IP" uname -m) || { echo "cannot reach the MPC at $IP"; exit 2; }
case "$ARCH" in arm*) ;; *) echo "the device is $ARCH, not a 32-bit MPC"; exit 2 ;; esac
D=/tmp/mpcopt-cycles.$$.$RANDOM
ssh "${OPTS[@]}" "root@$IP" "mkdir -m 700 '$D'" || { D=; echo "cannot make a folder on the MPC"; exit 2; }
# some devices take only the older copy protocol (-O)
copy() { scp -q "${OPTS[@]}" "$1" "$2" 2>/dev/null || scp -q -O "${OPTS[@]}" "$1" "$2"; }
ENVS=""
if [ -n "${MPC_OPT_EVENTS:-}" ]; then copy "$MPC_OPT_EVENTS" "root@$IP:$D/events.txt"; ENVS="MPC_OPT_EVENTS=$D/events.txt"; fi
for V in MPC_OPT_SILENT MPC_OPT_INPUT MPC_OPT_MARK MPC_OPT_SKIP MPC_OPT_FZ MPC_OPT_INPLACE MPC_OPT_BLOCK; do
  [ -z "${!V:-}" ] || ENVS="$ENVS $V='${!V}'"
done
[ -z "${DEV_DATA:-}" ] || tar -C "$DEV_DATA" -cf - . | ssh "${OPTS[@]}" "root@$IP" "tar -C '$D' -xf -" || { echo "could not copy $DEV_DATA to the MPC"; exit 2; }
copy "$TMP/cycles-mpc" "root@$IP:$D/cycles-mpc"; copy "$TMP/$LIBNAME" "root@$IP:$D/$LIBNAME"
for MODE in count sample; do
  ssh "${OPTS[@]}" "root@$IP" "cd '$D' && chmod +x cycles-mpc && env $ENVS MPC_OPT_CYCLES=$MODE MPC_OPT_CYCLES_OUT=result.txt taskset $MASK ./cycles-mpc $K $BLOCKS > out.txt 2> err.txt && cat result.txt && { [ $MODE = sample ] || grep 'no such parameter' err.txt >&2 || true; } || { tail -n 3 err.txt >&2; exit 1; }" \
    > "$OUT/cycles-$MODE.txt" || { echo "the $MODE run failed on the MPC"; exit 1; }
done
grep -q '^cycles [0-9]' "$OUT/cycles-count.txt" && grep -q '^at ' "$OUT/cycles-sample.txt" || { echo "the runs gave no result"; exit 1; }
echo "k=$K: $(awk '$1 == "blocks" { print $2 }' "$OUT/cycles-count.txt") blocks of $N frames, from block 200 on"
awk -v n="$N" '$2 ~ /^[0-9]/ { v[$1] = $2 }
  function rate(name, what) { if (name in v) printf "  %-28s %10.3f per 1000 instructions\n", what, 1000 * v[name] / v["instructions"] }
  END { f = v["blocks"] * n; if (!v["instructions"]) v["instructions"] = 1
        printf "  %-28s %10.1f per frame (%.2f %% of a core at 1.608 GHz)\n", "cycles", v["cycles"] / f, 100 * v["cycles"] / f * 44100 / 1.608e9
        printf "  %-28s %10.1f per frame\n", "instructions", v["instructions"] / f
        printf "  %-28s %10.2f\n", "instructions per cycle", v["instructions"] / v["cycles"]
        rate("mispredicts", "mispredicted branches"); rate("l1d-misses", "L1 data misses"); rate("l1i-misses", "L1 instruction misses"); rate("l2-misses", "L2 misses") }' "$OUT/cycles-count.txt"
PERFRAME=$(awk -v n="$N" '{ v[$1] = $2 } END { print v["cycles"] / v["blocks"] / n }' "$OUT/cycles-count.txt")
awk '$1 == "lost" && $2 > 0 { print "note: " $2 " samples were lost" } $1 == "at" { t += $4 } END { if (t < 2000) print "note: only " t " samples: give it more blocks" }' "$OUT/cycles-sample.txt"
# each address to its function; a library of the MPC counts as one entry, since its files name none
{ nm -n "$PROGRAM.so" 2>/dev/null || true; } | awk '$2 ~ /^[TtWw]$/ && $3 !~ /^[$]/ { print $1, $3 }' > "$TMP/symbols"
cat > "$TMP/common.awk" <<'A'
function hex(s,   i, v) { v = 0; for (i = 1; i <= length(s); ++i) v = v * 16 + index("0123456789abcdef", substr(s, i, 1)) - 1; return v }
A
echo
[ -s "$TMP/symbols" ] || echo "note: $LIBNAME has no function names (built with -s): use the one count.sh builds"
echo "cycles by function (the 20 largest)"
printf "%10s %12s  %s\n" "share" "per frame" "function"
awk -v LIB="$LIBNAME" -v SYMS="$TMP/symbols" "$(cat "$TMP/common.awk")"'
  function find(a,   lo, hi, mid) { lo = 1; hi = ns
    while (lo < hi) { mid = int((lo + hi + 1) / 2); if (addr[mid] <= a) lo = mid; else hi = mid - 1 }
    return ns && addr[lo] <= a ? name[lo] : "(" LIB ", no name)" }
  BEGIN { while ((getline line < SYMS) > 0) { split(line, p, " "); v = hex(p[1]); addr[++ns] = v - v % 2; name[ns] = p[2] } }
  $1 == "at" { t += $4; n[$2 == LIB ? find(hex($3)) : "(" $2 ")"] += $4 }
  END { for (f in n) printf "%.4f %s\n", 100 * n[f] / t, f }' "$OUT/cycles-sample.txt" | sort -k1,1nr > "$TMP/functions"
head -n 20 "$TMP/functions" | c++filt | awk -v c="$PERFRAME" '{ s = $1; sub(/^[^ ]+ /, ""); printf "%9.1f%% %12.1f  %s\n", s, s * c / 100, substr($0, 1, 110) }'
OBJ=
for C in "${OBJDUMP:-}" llvm-objdump arm-linux-gnueabihf-objdump; do [ -z "$C" ] || ! command -v "$C" > /dev/null || { OBJ=$C; break; }; done
[ -n "$OBJ" ] || { echo; echo "no llvm-objdump or arm-linux-gnueabihf-objdump: no stretches and no listing"; exit 0; }
"$OBJ" -d --no-show-raw-insn "$PROGRAM.so" 2>/dev/null > "$TMP/dis"
echo
echo "stretches with the most cycles (the 15 largest)"
printf "%10s %12s %13s  %s\n" "share" "per frame" "instructions" "from - to, in"
# first pass: samples per address; second pass: the listing. A stretch is hot instructions with fewer than
# 32 cold ones between them.
awk -v LIB="$LIBNAME" -v LST="$TMP/lst" "$(cat "$TMP/common.awk")"'
  function flush() { if (first != "" && sum > 0) printf "%.4f %d %s %s %s\n", 100 * sum / t, upto, first, last, fn; first = ""; sum = run = upto = cold = 0 }
  FNR == NR { if ($1 == "at") { t += $4; if ($2 == LIB) n[$3] += $4 } next }
  /^[0-9a-f]+ <.*>:$/ { flush(); if (total > 0) { printf "%s", body > LST }
                        fn = $2; gsub(/[<>:]/, "", fn); body = "\n" $0 "\n"; total = 0; next }
  /^ *[0-9a-f]+:/ { a = $1; sub(/:.*/, "", a); s = n[a] + 0; total += s; text = $0; sub(/^ *[0-9a-f]+: */, "", text)
                    body = body sprintf("%8s %s  %s\n", a, s > 0 ? sprintf("%6.2f%%", 100 * s / t) : "       ", text)
                    if (s * 4000 > t) { if (first == "") { first = a; run = 0 } sum += s; ++run; upto = run; last = a; cold = 0 }
                    else if (first != "") { sum += s; ++run; if (++cold >= 32) flush() } }
  END { flush(); if (total > 0) printf "%s", body > LST }' "$OUT/cycles-sample.txt" "$TMP/dis" | sort -k1,1nr | head -n 15 | c++filt \
  | awk -v c="$PERFRAME" '{ f = $5; for (j = 6; j <= NF; ++j) f = f " " $j; printf "%9.1f%% %12.1f %13d  %s - %s, %s\n", $1, $1 * c / 100, $2, $3, $4, substr(f, 1, 80) }'
c++filt < "$TMP/lst" > "$OUT/cycles.lst"
echo
echo "each instruction's share: $OUT/cycles.lst"
