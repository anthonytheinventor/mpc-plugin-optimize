#!/bin/bash
# getlib.sh <mpc-ip> [folder]
#
# Copies the C library of a 32-bit MPC to this computer, so count.sh, profile.sh and bitcheck.sh can
# run a plugin with the MPC's own math functions (sinf, tanhf, powf and so on). A release calls some
# of them, and they round and cost differently from the ones a self-contained program carries.
#   mpc-ip   the address of an MPC with developer mode on. Files are only read there. Get the owner's
#            agreement first.
#   folder   where to put them (default ~/.cache/mpc-plugin-optimize/mpc-lib, where the other scripts
#            look by themselves; for any other folder set MPC_OPT_LIB to it). It must be new, or one
#            this script made: a folder that already holds something named lib or usr is refused.
# It copies seven files, about 2 MB in all. Run it again after an update of the MPC's system. The
# files are part of the MPC's firmware: keep them on this computer and out of your project.
# Needs: ssh, scp, readelf and qemu-arm, which checks the copy. Linux or WSL.
set -euo pipefail
[ $# -ge 1 ] || { sed -n '2,14p' "$0"; exit 2; }
. "$(cd "$(dirname "$0")" && pwd)/mpclib.sh"
IP=$1; DIR=${2:-$LIB_DEFAULT}
for C in ssh scp readelf qemu-arm; do command -v "$C" > /dev/null || { echo "$C is needed"; exit 2; }; done
# Only a folder this script made is ever written over, and nothing in it is deleted.
MARK="$DIR/.made-by-getlib"
if [ ! -f "$MARK" ]; then
  for X in lib usr; do
    if [ -e "$DIR/$X" ] || [ -L "$DIR/$X" ]; then
      echo "$DIR already holds $X, and getlib.sh did not make it: name a new folder. Nothing was changed."; exit 2
    fi
  done
fi
mkdir -p "$(dirname "$DIR")"
W=$(mktemp -d "$(dirname "$DIR")/getlib.XXXXXX"); trap 'rm -rf "$W"' EXIT
mkdir "$W/lib"
OPTS=(-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR
      -o "UserKnownHostsFile=$W/known_hosts")
ARCH=$(ssh "${OPTS[@]}" "root@$IP" uname -m < /dev/null) || { echo "cannot reach the MPC at $IP"; exit 2; }
case "$ARCH" in arm*) ;; *) echo "the device is $ARCH, not a 32-bit MPC"; exit 2 ;; esac
for F in ld-linux-armhf.so.3 libc.so.6 libm.so.6 libpthread.so.0 libdl.so.2 librt.so.1 libgcc_s.so.1; do
  # some devices take only the older copy protocol (-O)
  scp -q "${OPTS[@]}" "root@$IP:/lib/$F" "$W/lib/$F" 2>/dev/null || scp -q -O "${OPTS[@]}" "root@$IP:/lib/$F" "$W/lib/$F" \
    || { echo "could not copy /lib/$F"; exit 2; }
  readelf -h "$W/lib/$F" 2>/dev/null | grep -q 'Machine:.*ARM' || { echo "/lib/$F is not a 32-bit ARM library"; exit 2; }
done
chmod 755 "$W"/lib/*
# libc.so.6 is a program too: it prints its version, which shows that the copy runs here
V=$(qemu-arm -cpu cortex-a15 "$W/lib/ld-linux-armhf.so.3" --library-path "$W/lib" "$W/lib/libc.so.6" 2>/dev/null | sed -n '1s/.*version \([0-9.]*[0-9]\).*/\1/p') || true
[ -n "$V" ] || { echo "the copied library does not run under qemu-arm, so nothing was kept"; exit 2; }
mkdir -p "$DIR"; : > "$MARK"; mkdir -p "$DIR/lib" "$DIR/usr"
mv -f "$W"/lib/* "$DIR/lib/"
[ -L "$DIR/usr/lib" ] || ln -s ../lib "$DIR/usr/lib"   # the MPC's loader looks in /usr/lib
echo "glibc $V from the MPC is in $DIR"
if [ "$DIR" = "$LIB_DEFAULT" ]; then echo "count.sh, profile.sh and bitcheck.sh use it from now on (MPC_OPT_LIB=none turns it off)"
else echo "to use it: export MPC_OPT_LIB=\"$DIR\""; fi
