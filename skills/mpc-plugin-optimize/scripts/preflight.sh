#!/usr/bin/env bash
# preflight.sh [sdk-dir] [mpc-ip]
#
# Checks that this machine has what the scripts need, and prints how to get what is missing. Run it
# before the first measurement on a machine. It installs nothing and writes only to a temporary
# folder that it deletes.
#
#   Required  a Linux shell, zig, qemu-arm 8.1 or later, the basic tools, and the SDK folder when one is
#             given. At the end it builds a tiny plugin for arm32 and counts it with count.sh, which
#             proves that the tools work together.
#   Optional  what lineprof.sh, the arm64 half of bitcheck.sh and the device scripts need, with what is
#             lost without each, and a copy of the MPC's C library (getlib.sh).
#   Device    only with an address: connects once over ssh, as devtime.sh does, and asks the MPC for its
#             processor type. Nothing is copied or changed there. Get the owner's agreement first.
#
# Uses ZIG, ADDR2LINE and OBJDUMP as the other scripts do. The first run takes longer, since zig
# builds its C library for arm32 once.
# Exit code 0 when everything required works, 2 when something required is missing or does not work.
set -uo pipefail
case "${1:-}" in -h|--help) sed -n '2,19p' "$0"; exit 0 ;; esac
SDK=${1:-}; IP=${2:-}
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/mpclib.sh"
ZIG=${ZIG:-zig}
BAD=0; LESS=0
ok()   { printf '  ok       %s\n' "$1"; }
bad()  { printf '  MISSING  %s\n' "$1"; BAD=$((BAD + 1)); fix "${2:-}"; }
fail() { printf '  FAILED   %s\n' "$1"; BAD=$((BAD + 1)); fix "${2:-}"; }
less() { printf '  missing  %s\n' "$1"; LESS=$((LESS + 1)); fix "${2:-}"; }
fix()  { [ -z "$1" ] || printf '           -> %s\n' "$1"; }
have() { command -v "$1" > /dev/null 2>&1; }
pkg()  { if have apt-get; then echo "sudo apt install $1"; else echo "install ${2:-$1} with your package manager (Debian and Ubuntu call it $1)"; fi; }

if [ "$(uname -s)" != Linux ]; then
  echo "This shell is $(uname -s), not Linux, and the scripts need Linux. On Windows run them in WSL;"
  echo "from Git Bash: MSYS_NO_PATHCONV=1 wsl bash <path as /mnt/c/...>/preflight.sh"
  exit 2
fi
W=$(mktemp -d) || { echo "cannot make a temporary folder"; exit 2; }
trap 'rm -rf "$W"' EXIT

echo "Required"
ZIGOK=no
# $ZIG may be a command with arguments ("python3 -m ziglang"), so it stays unquoted
if V=$($ZIG version 2>/dev/null) && [ -n "$V" ]; then ok "zig $V ($ZIG)"; ZIGOK=yes
else
  # build.py of the SDK may have put a zig of its own there
  ENVPY=${SDK:+$SDK/.sdk-tools/zigenv/bin/python}
  [ -n "$ENVPY" ] && "$ENVPY" -m ziglang version > /dev/null 2>&1 || ENVPY=
  if [ -n "$ENVPY" ]; then bad "zig ($ZIG does not run, but the SDK has its own)" "export ZIG=\"$ENVPY -m ziglang\""
  else bad "zig ($ZIG does not run)" "python3 -m venv ~/zigenv && ~/zigenv/bin/pip install ziglang && export ZIG=\"\$HOME/zigenv/bin/python -m ziglang\""; fi
fi
QEMUOK=no
if have qemu-arm; then
  V=$(qemu-arm --version 2>/dev/null | sed -n '1s/.*version \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p')
  MAJOR=${V%%.*}; MINOR=${V#*.}
  if [ -z "$V" ]; then fail "qemu-arm: does not report a version ($(command -v qemu-arm))"
  elif [ "$MAJOR" -gt 8 ] || { [ "$MAJOR" -eq 8 ] && [ "$MINOR" -ge 1 ]; }; then ok "qemu-arm $V"; QEMUOK=yes
  else fail "qemu-arm $V is too old: 8.1 or later is needed" "use a newer distribution (Ubuntu 24.04 has 8.2) or build qemu from source"; fi
elif have qemu-arm-static; then
  bad "qemu-arm (only qemu-arm-static is here)" "sudo ln -s $(command -v qemu-arm-static) /usr/local/bin/qemu-arm"
else bad "qemu-arm" "$(pkg qemu-user)"; fi
NEED=yes
need() {  # tool, package
  if have "$1"; then FOUND="$FOUND $1"; else bad "$1" "$(pkg "$2")"; NEED=no; fi
}
FOUND=
need nm binutils; need readelf binutils; need c++filt binutils; need awk mawk; need cmp diffutils
[ -z "$FOUND" ] || ok "${FOUND# }"
if [ -z "$SDK" ]; then echo "  -        SDK folder: not given, so not checked (preflight.sh <sdk-dir>)"
elif [ ! -f "$SDK/framework/mpc_plugin.h" ]; then
  bad "SDK folder: no framework/mpc_plugin.h in $SDK" "give the top folder of an MPC Plugin SDK checkout"
elif [ "$ZIGOK" = yes ]; then
  echo '#include "mpc_plugin.h"' > "$W/sdk.cpp"
  if $ZIG c++ -O2 -std=c++17 -target arm-linux-musleabihf -mcpu=cortex_a17 -I"$SDK/framework" \
       -S -o "$W/sdk.s" "$W/sdk.cpp" > "$W/sdk.log" 2>&1; then ok "SDK folder: its framework compiles for arm32"
  else fail "SDK folder: its framework does not compile for arm32"; head -n 5 "$W/sdk.log" | sed 's/^/           /'; fi
else echo "  -        SDK folder: found, but not compiled without zig"; fi

# A tiny stereo gain, built as lineprof.sh builds a plugin and counted by count.sh.
if [ "$ZIGOK$QEMUOK$NEED" != yesyesyes ]; then echo "  -        trial count: not run, since a tool it needs is missing"
else
  cat > "$W/tiny.cpp" <<'CPP'
#include "vst2_min.h"
static VstIntPtr dispatch(AEffect*, VstInt32, VstInt32, VstIntPtr, void*, float) { return 0; }
static void setParam(AEffect*, VstInt32, float) {}
static float getParam(AEffect*, VstInt32) { return 0.0f; }
static void run(AEffect*, float** in, float** out, VstInt32 n)
{
    for (VstInt32 i = 0; i < n; ++i) { out[0][i] = in[0][i] * 0.5f; out[1][i] = in[1][i] * 0.5f; }
}
extern "C" __attribute__((visibility("default"))) AEffect* VSTPluginMain(audioMasterCallback)
{
    static AEffect e = {};
    e.magic = 0x56737450; e.dispatcher = dispatch; e.setParameter = setParam; e.getParameter = getParam;
    e.numInputs = e.numOutputs = 2; e.flags = 1 << 4; e.processReplacing = run;
    return &e;
}
CPP
  if ! $ZIG c++ -O2 -g -std=c++17 -pthread -target arm-linux-musleabihf -mcpu=cortex_a17 -static \
       -I"$HERE" -I"$W" '-DSRC="tiny.cpp"' "$HERE/drive.cpp" -o "$W/tiny" > "$W/tiny.log" 2>&1; then
    fail "trial build: a tiny arm32 program does not build"; head -n 5 "$W/tiny.log" | sed 's/^/           /'
  elif env -u MPC_OPT_EVENTS -u MPC_OPT_SKIP -u MPC_OPT_THREADS -u MPC_OPT_BLOCK MPC_OPT_LIB=none DRIVE_BIN="$W/tiny" \
       bash "$HERE/count.sh" - - 0 300 "$W/out" > "$W/count.log" 2>&1 \
       && grep -q 'median [1-9]' "$W/count.log"; then
    ok "trial count: $(sed -n 's/.*median \([0-9.]*\) instructions.*/\1/p' "$W/count.log") instructions per frame for a stereo gain"
    ! grep -q 'slower method\|could not be counted' "$W/count.log" \
      || { less "the fast counter: counts work, but take several times longer"; grep 'slower method\|could not be counted' "$W/count.log" | sed 's/^/           /'; }
  else
    fail "trial count: count.sh did not count a tiny program"; tail -n 5 "$W/count.log" | sed 's/^/           /'
  fi
fi

echo "Optional"
# The same test lineprof.sh makes: can this addr2line read an arm32 program?
A2L=; OBJ=
if [ -s "$W/tiny" ]; then
  M=$(nm "$W/tiny" | awk '$3 == "icMark" { print $1 }')
  for C in "${ADDR2LINE:-}" llvm-addr2line arm-linux-gnueabihf-addr2line addr2line; do
    [ -n "$C" ] && have "$C" || continue
    if printf '0x%x\n' $(( 0x$M & ~1 )) | "$C" -e "$W/tiny" 2>/dev/null | grep -q ':[0-9]'; then A2L=$C; break; fi
  done
  if [ -n "$A2L" ]; then ok "$A2L (lineprof.sh)"
  else less "an addr2line that reads arm32 programs: without it lineprof.sh, the cost by source line, does not run" "$(pkg binutils-arm-linux-gnueabihf)"; fi
else echo "  -        addr2line: not checked without the trial build"; fi
for C in "${OBJDUMP:-}" llvm-objdump arm-linux-gnueabihf-objdump; do
  [ -n "$C" ] && have "$C" || continue
  OBJ=$C; break
done
if [ -n "$OBJ" ]; then ok "$OBJ (lineprof.sh, cycles.sh)"
else less "llvm-objdump or arm-linux-gnueabihf-objdump: without it lineprof.sh leaves out the instruction mix and cycles.sh the listing" "$(pkg binutils-arm-linux-gnueabihf)"; fi
if have qemu-aarch64; then ok "qemu-aarch64 (bitcheck.sh)"
else less "qemu-aarch64: without it bitcheck.sh proves the 32-bit build only" "$(pkg qemu-user)"; fi
if have mawk; then ok "mawk"; else less "mawk: without it profiles take several times longer" "$(pkg mawk)"; fi
if have python3; then ok "python3 (order.py)"; else less "python3: without it order.py cannot order an assembly block" "$(pkg python3)"; fi
if have curl; then ok "curl (openmpc-bench.sh)"
else less "curl: without it openmpc-bench.sh cannot fetch the Open MPC bench" "$(pkg curl)"; fi
if have ssh && have scp; then ok "ssh, scp (devtime.sh, cycles.sh, openmpc-bench.sh)"
else less "ssh and scp: without them nothing can be timed on an MPC, and every result is a count" "$(pkg openssh-client openssh)"; fi

LIB=; LIBERR=$(find_lib) || true; [ -n "$LIBERR" ] || find_lib
if [ -n "$LIBERR" ]; then less "${LIBERR%% (*}" "getlib.sh <mpc-ip>, with the owner's agreement"
elif [ "${MPC_OPT_LIB:-}" = none ]; then echo "  -        the MPC's C library: turned off (MPC_OPT_LIB=none)"
elif [ -z "$LIB" ]; then
  less "a copy of the MPC's C library: without it counts and bitcheck.sh use their own math functions, which round and cost a little differently" "getlib.sh <mpc-ip>, with the owner's agreement"
elif [ ! -s "$W/tiny" ]; then echo "  -        the MPC's C library: $LIB, not tried without the trial build"
elif build_pair "$W" "$W/tiny.cpp" "$HERE/drive.cpp" "$W/drive-mpc" > "$W/pair.log" 2>&1 \
     && env -u MPC_OPT_EVENTS -u MPC_OPT_SKIP -u MPC_OPT_THREADS -u MPC_OPT_BLOCK DRIVE_BIN="$W/drive-mpc" \
        bash "$HERE/count.sh" - - 0 300 "$W/outlib" > "$W/pair.log" 2>&1 && grep -q 'median [1-9]' "$W/pair.log"; then
  ok "the MPC's C library, with a trial count ($LIB)"
else less "the MPC's C library in $LIB: a trial count with it failed" "run getlib.sh again, or set MPC_OPT_LIB=none"; tail -n 3 "$W/pair.log" | sed 's/^/           /'; fi

if [ -n "$IP" ]; then
  echo "Device"
  if ! have ssh; then bad "ssh, to reach the MPC at $IP"
  elif ARCH=$(ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR \
       -o "UserKnownHostsFile=$W/known_hosts" "root@$IP" uname -m 2> "$W/ssh.log" < /dev/null); then
    case "$ARCH" in
      arm*) ok "the MPC at $IP answers and is a 32-bit model ($ARCH)" ;;
      *) fail "the device at $IP is $ARCH, not a 32-bit MPC" ;;
    esac
  else
    fail "the MPC at $IP does not answer over ssh" "check the address, that developer mode is on, and that the MPC accepts this machine's ssh key"
    head -n 3 "$W/ssh.log" | sed 's/^/           /'
  fi
fi

echo
if [ "$BAD" -gt 0 ]; then echo "NOT READY: $BAD to fix first, $LESS optional missing"; exit 2; fi
if [ "$LESS" -gt 0 ]; then echo "READY, with $LESS optional missing"; else echo "READY"; fi
