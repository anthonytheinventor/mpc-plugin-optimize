#!/bin/bash
# devtime.sh <device-ip> <old drive> <new drive> [k] [blocks] [rounds]
#
# Times two builds of the harness on an MPC, alternating old, new, old, new, and prints the thread
# CPU time of every run, then the mean, the 99th percentile and the worst block of each build. This is
# the measurement that decides whether a change is a win (SKILL.md, steps 8 and 9). When a run gives no
# time it prints INCOMPLETE and no result, with exit code 1.
#   old drive, new drive   the programs count.sh leaves as <out-dir>/drive-mpc, each with its
#            drive-mpc.so beside it: the plugin built as a release, so it calls the MPC's own math
#            library. Two self-contained programs (<out-dir>/drive) work too, with their own math.
#   k        parameters set to random values before each block (default 0 = steady state)
#   blocks   blocks per run (default 4000, about 12 seconds of audio)
#   rounds   how many times each build runs (default 3)
# MPC_OPT_EVENTS names an events file for the scenario; it is copied along. MPC_OPT_SILENT,
# MPC_OPT_INPUT, MPC_OPT_MARK, MPC_OPT_SKIP, MPC_OPT_FZ, MPC_OPT_INPLACE and MPC_OPT_BLOCK are passed
# on. MPC_OPT_TOP=5 also prints the five costliest blocks of every run, by number. DEV_DATA
# names a folder whose contents are copied beside the programs, for a plugin that loads files from its
# own folder.
# The programs go to a new folder under /tmp on the MPC, which is deleted afterwards. Nothing is
# installed and the MPC app keeps running. Get the owner's agreement first.
# Environment: OUT (default ./mpc-opt-out; the result goes to <OUT>/devtime.txt and the device's
#   host key to <OUT>/known_hosts), DEV_CPUMASK (default 4 = core 2; try each core once and use the
#   quietest, reference section 14), DEV_LINE (default thread: the calling thread's CPU time;
#   process: the whole process, for a plugin that does its work on a thread of its own).
# Give the same build twice to see the run-to-run spread before trusting a small difference.
# Needs: ssh and scp, and an MPC with developer mode on. Linux or WSL.
set -euo pipefail
[ $# -ge 3 ] || { sed -n '2,26p' "$0"; exit 2; }
IP=$1; OLD=$2; NEW=$3; K=${4:-0}; BLOCKS=${5:-4000}; ROUNDS=${6:-3}
OUT=${OUT:-mpc-opt-out}
MASK=${DEV_CPUMASK:-4}
LINE=${DEV_LINE:-thread}
[ -f "$OLD" ] && [ -f "$NEW" ] || { echo "no such file: $OLD or $NEW"; exit 2; }
. "$(cd "$(dirname "$0")" && pwd)/mpclib.sh"
PAIRS=0; for P in "$OLD" "$NEW"; do ! is_pair "$P" || PAIRS=$((PAIRS + 1)); done
case "$PAIRS" in
  2) for P in "$OLD" "$NEW"; do [ -f "$P.so" ] || { echo "no such file: $P.so (the plugin half of $P)"; exit 2; }; done ;;
  1) echo "one program is self-contained and the other is not: give two drive-mpc programs, or two drive programs"; exit 2 ;;
  0) echo "note: these programs carry their own math functions; count.sh's drive-mpc uses the MPC's, as a release does" ;;
esac
mkdir -p "$OUT"
OPTS=(-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR
      -o "UserKnownHostsFile=$OUT/known_hosts")
ARCH=$(ssh "${OPTS[@]}" "root@$IP" uname -m) || { echo "cannot reach the MPC at $IP"; exit 2; }
case "$ARCH" in arm*) ;; *) echo "the device is $ARCH, not a 32-bit MPC"; exit 2 ;; esac
D=/tmp/mpcopt-time.$$.$RANDOM
ssh "${OPTS[@]}" "root@$IP" "mkdir -m 700 '$D'" || { echo "cannot make $D on the MPC"; exit 2; }
clean() { ssh "${OPTS[@]}" "root@$IP" "rm -rf '$D'" || true; }
trap clean EXIT
# some devices take only the older copy protocol (-O)
copy() { scp -q "${OPTS[@]}" "$1" "$2" 2>/dev/null || scp -q -O "${OPTS[@]}" "$1" "$2"; }
# each build in a folder of its own, since the two plugin libraries have the same name
ssh "${OPTS[@]}" "root@$IP" "mkdir '$D/old' '$D/new'"
ENVS=""
if [ -n "${MPC_OPT_EVENTS:-}" ]; then
  copy "$MPC_OPT_EVENTS" "root@$IP:$D/events.txt"
  ENVS="MPC_OPT_EVENTS=$D/events.txt"
fi
for V in MPC_OPT_SILENT MPC_OPT_INPUT MPC_OPT_TOP MPC_OPT_MARK MPC_OPT_SKIP MPC_OPT_FZ MPC_OPT_INPLACE MPC_OPT_BLOCK; do
  [ -z "${!V:-}" ] || ENVS="$ENVS $V='${!V}'"
done
if [ -n "${DEV_DATA:-}" ]; then
  tar -C "$DEV_DATA" -cf - . | ssh "${OPTS[@]}" "root@$IP" "tar -C '$D/old' -xf - && cp -r '$D/old/.' '$D/new/'" || { echo "could not copy $DEV_DATA to the MPC"; exit 2; }
fi
for B in old new; do
  P=$OLD; [ "$B" = old ] || P=$NEW
  N=$(basename "$P")
  copy "$P" "root@$IP:$D/$B/$N"; [ "$PAIRS" = 0 ] || copy "$P.so" "root@$IP:$D/$B/$N.so"
  ssh "${OPTS[@]}" "root@$IP" "cd '$D/$B' && chmod +x '$N' && ln -s '$N' run-me" || { echo "could not prepare the $B program on the MPC"; exit 2; }
done
CMD="true"
for R in $(seq 1 "$ROUNDS"); do
  for B in old new; do
    CMD="$CMD; echo \"round $R $B \$(cd '$D/$B' && env $ENVS taskset $MASK ./run-me $K $BLOCKS 2>err.txt | grep '$LINE CPU\|^costliest' || { echo 'FAILED:'; tail -n 2 err.txt; })\""
  done
done
ssh "${OPTS[@]}" "root@$IP" "$CMD" | tee "$OUT/devtime.txt"
# an events line or a skipped name that the plugin does not know means another scenario was timed
ssh "${OPTS[@]}" "root@$IP" "grep -h 'no such parameter' '$D/new/err.txt'" || true
# Every round must have given one time for each build: a mean over some of them, or over one round
# twice, proves nothing.
awk -v want="$ROUNDS" '
  $1 == "round" && ($3 == "old" || $3 == "new") && / CPU time: mean / {
    b = $3; seen[$2 " " b]++
    for (i = 4; i < NF; ++i) if (($i == "mean" || $i == "p99" || $i == "worst") && $(i + 1) ~ /^[0-9]+([.][0-9]+)?$/) {
      k = b $i; x = $(i + 1) + 0; s[k] += x; got[$2 " " b]++
      if (!(k in lo) || x < lo[k]) lo[k] = x
      if (!(k in hi) || x > hi[k]) hi[k] = x } }
  END {
    split("old new", o2, " ")
    for (r = 1; r <= want; ++r) for (j = 1; j <= 2; ++j) { k = r " " o2[j]
      if (seen[k] != 1 || got[k] != 3) bad = bad (bad == "" ? "" : ", ") "round " r " " o2[j] (seen[k] > 1 ? " (more than one)" : "") }
    if (bad != "") { printf "INCOMPLETE: no single valid time for %s, so there is no result\n", bad; exit 1 }
    printf "over %d rounds, in %% of a block (lowest to highest run):\n", want
    split("mean p99 worst", m, " ")
    for (j = 1; j <= 3; ++j) { a = "old" m[j]; c = "new" m[j]; o = s[a] / want; w = s[c] / want
      printf "  %-5s  old %.3f (%.2f to %.2f)  new %.3f (%.2f to %.2f)  %+.1f %%%s\n", m[j], o, lo[a], hi[a], w, lo[c], hi[c], (o > 0 ? 100 * (w - o) / o : 0),
        (lo[c] <= hi[a] && lo[a] <= hi[c] ? "  ranges overlap: no measured difference" : "") } }' "$OUT/devtime.txt" > "$OUT/devtime.sum" || { cat "$OUT/devtime.sum"; exit 1; }
tee -a "$OUT/devtime.txt" < "$OUT/devtime.sum"; rm -f "$OUT/devtime.sum"
