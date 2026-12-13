# Assembly for a hot step

Read this when the candidate list is empty, the plugin is still too slow, and one step of its loop holds
most of the time. It belongs to [SKILL.md](SKILL.md), whose loop and rules apply unchanged; "section n"
means that section of [reference.md](reference.md), and the tags (device), (counted), (inferred) mean
the same here.

The figures come from three circuit solvers, steps that hold 60 values or more at once against 32 d
registers. Only the third was timed on a device. Its C++ had already been optimized, and assembly took
another 18 to 32 % off the whole plugin with every output bit the same (device).

**The first version of that assembly was slower than the C++.** It ran 13 % fewer instructions and took
11 % more time at one loud setting and 16 % more at another (device). Its instructions stood in the order
a person reads them, and the processor spent its time waiting for results. So three rules come first:

1. **Time the first piece on the device before writing the second.** The count cannot show this fault.
   With no device, tell the owner that the result may be slower, and leave the assembly off by default.
2. **Put the instructions in order by search** (`order.py`), never by hand.
3. **Give the processor something else to do while it waits.** This is where most of the gain was.

## Is it the right tool?

- **Spot the case.** Sort the hot step's instructions into arithmetic and the rest (loads, stores,
  moves, address math). In two solvers a step was about 480 instructions, perhaps half of them
  arithmetic, and about 1770, of which 620 were arithmetic (counted).
- **Try C++ first.** Put two like calculations in one vector, keep the state in a ring instead of
  shifting it along, hold coefficients in the order the step uses them, and copy what the step needs
  into locals. One solver fell from 480 to 350 instructions a step that way; its assembly took 216
  (counted). In the timed solver, rearranging the C++ saved 2.5 to 4 % of the time (device).
- **See where the cycles go.** `cycles.sh` reads the processor's own counters on the MPC. A hot step
  with well under one instruction per cycle, few mispredicted branches and few cache misses is
  waiting for its own results: 0.70 per cycle in the timed solver's C++, 0.57 in the first assembly
  (device). That is what this page fixes. If it misses the cache or mispredicts, fix that first.
- **The price is upkeep.** Every later change to that arithmetic is made twice. Freeze the algorithm
  first, get the owner's yes, and say so in the code.

## What instructions cost

Cycles on an MPC One+ (device). Two lanes in a d register, float unless it says otherwise.

| Until the result can be used | |
|---|---|
| `vadd`, `vsub`, `vmin`, `vmax`, `vcvt`, compares | 5 |
| `vmul` | 4 |
| `vmla`, `vmls`, `vfma`, from a factor; `vrecps` | 8 |
| `vmla` from the running sum, when a `vmla` made that sum | 4 |
| ... when a `vmul` made it | 5 |
| ... when a `vadd` or a load made it | 8 |
| `vrecpe`, `vrecps` and `vmul`: a reciprocal | 17 |
| `vabs`, `vneg`, `vbsl`, `vtrn`, `vand`, `vorr` | 3 |
| Integer `vmin` | 4 |
| d register to core registers, an address, a load | 10 |
| Store a d register and load it again | 5 |
| Store two halves and load them as one d register | 7 |

| How many start | |
|---|---|
| Float math on d registers | 1 a cycle |
| Float math on q registers | 1 every 2 cycles, the same work per cycle |
| `vand`, `vorr`, `vabs`, `vneg`, `vbsl` | 2 a cycle |
| `vldr` | 8 in 5 cycles |
| `vldm`, `vstm`, `vstr` | 1 d register a cycle |
| `vmov` from a d register to core registers | 1 every 4 cycles |

What follows from them:

- **Use d registers.** A q operation costs what two d ones cost, and both halves wait for whichever
  input comes last.
- **Use single `vldr`, not `vldm`.** It counts as more instructions and takes a third less time, and each
  load can stand where it is wanted.
- **Spill freely.** Memory costs 5 cycles there and back and stays out of the way of the math. Loading a
  constant again is cheaper than keeping it in a register.
- **Add products up with `vmla`,** each one's sum feeding the next, and start the sum with a `vmul`.
- **A branch on a float compare holds up about 7 cycles** while the result crosses to a core register.
  Start other work beside it.
- **Clamp an index in integers.** `max` with 0, `min` with a whole number and convert to signed gives the
  same result as convert to unsigned, then integer `vmin`, for every input, NaN included. The second
  form is shorter and uses the unit that float math leaves idle.

## Order the instructions

The processor runs instructions out of order, but only so many NEON ones can wait for their inputs at a
time. When those places are full, nothing behind them is looked at. Code in reading order fills them with
one long chain while independent work stands further down.

How many places there are is not settled. In a clean test, two chains of adds still ran side by side when
they alternated every 12 instructions, and only partly at 16 (device). Real blocks behave as if there
were fewer: a model with 5 places came within 8 % of the measured time of six blocks, and one with 8 was
up to 28 % too fast. Use 5 for ordering.

| The same block (device, cycles) | Instructions | Reading order | Searched order |
|---|---|---|---|
| Half a step | 212 | 385 | 317 |
| The end of a sample | 126 | 122 | 81 |

Changing `vldm` to `vldr` alone took the first block only from 385 to 380.

`order.py <block.txt> -o <header>` does this. The block is a text file with one instruction a line and named
values in place of register numbers. The script searches for a good order with that model, loads values
again where that saves a register, gives out the registers, checks that the result still makes the same
calculations, and writes a C macro. The comment at its top explains the format. Keep the block files and
the command in the project, since the header is generated from them.

```cpp
#if defined(__arm__) && !defined(STEP_IN_CPP)   // the compile switch that turns it off
    __asm__ volatile(STEP "\n9:\n"              // 9: the label of its @exit lines
                     : [t0] "=&r"(t0), [t1] "=&r"(t1)
                     : [s] "r"(&state), [k] "r"(&coefficients)
                     : "d0", /* ... all 32 ... */ "d31", "cc", "memory");
#else
    stepInCpp(state, coefficients);
#endif
```

- `order.py --seconds 0` prints the model's cycles for a block without changing it. A block may hold
  several hundred instructions; give a long one two or three minutes.
- If no order fits the registers, lower `--reload` first.
- The model is for choosing between orders. The device decides.

## Larger blocks with independent work inside

Ordering alone brought the timed solver from 11 to 16 % slower than the C++ to 2 to 4 % faster at the loud
settings (device). A well-ordered block still idles where one chain ends in a result everything else
needs. Joining pieces that do not depend on each other took the gain to 18 % and more:

| Work (device, cycles) | Separate, each in its best order | One block |
|---|---|---|
| Two half steps and the end of the sample, with the test that chooses them | 711 and the test | 668 |
| Four quarter steps and the same | 1390 and the test | 1239 |
| One sample in one step, four samples in a block | 389 | 370 |

Ways to find independent work without changing a bit:

- **Guess, and check meanwhile.** Where a test chooses between a short and a long way, take the way the
  last sample took and run the test beside its first part. If the guess was wrong, the block stores
  nothing and the ordinary route runs. The last sample's choice was right 65 to 99 % of the time.
- **Several samples in one block, with a way out after each.** Store a sample's results before the next way
  out, so whoever takes over finds the state as if the samples had been done one by one.
- **Do both and select.** Where the two channels need different ways, a mask keeps the right result in each
  lane. One channel's test must still never change the other's result (section 5).

**Do not throw finished work away.** A block that meets a rare condition at its end and leaves the whole
sample to the C++ pays twice, and such samples come many at a time. In the timed solver the mean and the
99th percentile improved while the worst block went from 31 to 35 % of a 32-frame block. Handing the
finished values over, so that the C++ did only the last part, brought it to 25 % (device). In another
solver a case that looked rare ran often at the start of a loud sound, and leaving it in C++ took the
worst block to 81 % of a core, against 44 % with it in assembly (counted).

## Write it

- **For arm32 only.** Put it in a header behind `#if defined(__arm__)`, and keep the C++ for the 64-bit
  models, for the desktop, and as the version to check against.
- **Keep the bits.** Use the instruction the compiler used for each operation: `vmla.f32` rounds twice,
  `vfma.f32` once (section 5).
- **Guard the layout.** The assembly relies on member offsets: check each with
  `static_assert(offsetof(...))`.
- **For a long step, write a small generator** that prints the block files. It makes the next change
  possible. Keep it in the project.

## Prove it

Run `bitcheck.sh` as for any change, then test the assembly by itself:

- **Against its C++.** Build once with the switch off and once on, render many settings with both under the
  emulator, with flush-to-zero on and off, and compare every byte.
- **Cover every way out.** Count how often each block and each of its ways out ran. In the timed solver 480
  cases passed while several ways out had never run; 10,000 random cases found the settings that reach
  them.
- **Plant a mistake in every separately written path.** Turn one sum into a difference in a copy, in each
  block and each way out, and see some case come out different. One planted mistake per plugin is not
  enough here: it only shows that the path it sits in is tested. Give every such build its own `-D` number,
  since zig once took a changed copy of the same size for the earlier one and the mistake was never built.
- **Use more than one kind of sound.** Two routes of the timed solver never ran with the harness's usual
  noise, which is the same in both channels. Count and time with `MPC_OPT_INPUT=stereo` and
  `MPC_OPT_INPUT=music` too.
- **Look at the worst block,** at 32 frames as well as 128. `MPC_OPT_TOP=5` names the costliest blocks: the
  same numbers in every run are a real cost.
