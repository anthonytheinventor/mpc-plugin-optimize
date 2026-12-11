# shellcheck shell=bash disable=SC2034
# mpclib.sh: shared by count.sh, profile.sh, bitcheck.sh, devtime.sh and others. It is sourced, not run.
#
# A released plugin is a shared library that calls the MPC's own C library (glibc), and the math
# functions there (sinf, expf, tanhf) round and cost differently from the ones zig builds into a
# self-contained program. So the harness is built in two forms:
#   <name>                      self-contained (static): runs under qemu-arm on any computer
#   <name>-mpc, <name>-mpc.so   the plugin built as the SDK builds a release, and a small host that
#                               loads it: runs on an MPC, and under qemu-arm with a copy of the
#                               MPC's library
# MPC_OPT_LIB says where that copy is: a folder with lib/ld-linux-armhf.so.3, lib/libc.so.6 and
# lib/libm.so.6. Without it the scripts use the folder getlib.sh fills, when it is there;
# MPC_OPT_LIB=none turns it off.

LIB_DEFAULT="${XDG_CACHE_HOME:-$HOME/.cache}/mpc-plugin-optimize/mpc-lib"

# find_lib: sets LIB to the folder with the MPC's library, or to nothing
find_lib() {
  LIB=
  case "${MPC_OPT_LIB:-}" in
    none) ;;
    "") [ ! -f "$LIB_DEFAULT/lib/libm.so.6" ] || LIB=$LIB_DEFAULT ;;
    *) [ -f "$MPC_OPT_LIB/lib/libm.so.6" ] || { echo "MPC_OPT_LIB: no lib/libm.so.6 in $MPC_OPT_LIB (getlib.sh copies the library from an MPC)"; exit 2; }
       LIB=$MPC_OPT_LIB ;;
  esac
}

# is_pair <program>: is it the host half of a pair, which needs <program>.so beside it?
is_pair() { readelf -d "$1" 2>/dev/null | grep -q "NEEDED.*\[$(basename "$1")\.so\]"; }

# build_pair <sdk-dir> <plugin.cpp> <drive.cpp or render.cpp> <program>: writes <program> and <program>.so.
# The plugin gets the SDK's release flags (its tools/build.py), less the one that drops symbol names.
build_pair() {
  local FLAGS_32=(-O2 -std=c++17 -pthread -target arm-linux-gnueabihf.2.31 -mcpu=cortex_a17) N
  N=$(basename "$4")
  rm -f "$4" "$4.so"
  # $ZIG may be a command with arguments, so it stays unquoted
  ${ZIG:-zig} c++ "${FLAGS_32[@]}" -fPIC -shared -fvisibility=hidden -fvisibility-inlines-hidden -ffunction-sections \
    -fdata-sections -Wl,--gc-sections "-Wl,-soname,$N.so" -I"$1/framework" -I"$(dirname "$2")" -I"$(dirname "$3")" "$2" -o "$4.so" &&
  ${ZIG:-zig} c++ "${FLAGS_32[@]}" -I"$(dirname "$3")" "$3" "$4.so" '-Wl,-rpath,$ORIGIN' -o "$4"
}

# pick_program <out-dir>: which program a count or profile runs. Sets PROGRAM, LIB (empty = self-contained),
# LIBID (for the stamp) and RUN (the emulator and its arguments).
pick_program() {
  find_lib
  if [ -n "${DRIVE_BIN:-}" ]; then
    if is_pair "$DRIVE_BIN"; then
      [ "$(basename "$DRIVE_BIN")" = drive-mpc ] || { echo "a host and its plugin library must be named drive-mpc and drive-mpc.so"; exit 2; }
      [ -n "$LIB" ] || { echo "$DRIVE_BIN needs the MPC's library: run getlib.sh, or use the self-contained drive beside it"; exit 2; }
    else LIB=; fi
  fi
  RUN=(qemu-arm); LIBID=own; PROGRAM="$1/drive"
  if [ -n "$LIB" ]; then
    RUN=(qemu-arm -cpu cortex-a15 -L "$LIB"); PROGRAM="$1/drive-mpc"
    LIBID=$(cat "$LIB"/lib/lib[cm].so.6 | sha256sum | cut -c1-16)
  fi
}
program_hash() { { cat "$PROGRAM"; [ -z "$LIB" ] || cat "$PROGRAM.so"; } 2>/dev/null | sha256sum | cut -c1-16; }

# math_calls <library>: the math functions it takes from the MPC whose result or cost can differ
math_calls() {
  nm -D "$1" 2>/dev/null | awk '$1 == "U" { sub(/@.*/, "", $2); print $2 }' \
    | grep -E '^(a?(sin|cos|tan)h?|atan2|sincos|exp(2|10|m1)?|log(2|10|1p)?|pow|cbrt|hypot|fmod|erfc?|[lt]gamma)f?$' | sort | tr '\n' ' '
}
