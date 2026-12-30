#!/bin/bash
# Tests for bin/ntfs-mount and bin/ntfs-unmount. No root, no real drive: the
# scripts run against stand-ins for diskutil, mount, umount and ntfs-3g that
# keep their state in a temporary folder.
#
# Usage: tests/run.sh
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
export T
mkdir -p "$T/bin"
fails=0

# Each volume is a folder in $T/dev with the files: name, fs, native
# (macOS mount point), writable, windows (clean, cached or hibernated).
stub() { printf '#!/bin/bash\n%s\n' "$2" > "$T/bin/$1"; chmod +x "$T/bin/$1"; }
stub id 'echo 0'
stub sleep ':'
stub sync 'echo sync >> "$T/calls"'
stub mount 'cat "$T/mounts"'
stub diskutil '
echo "diskutil $*" >> "$T/calls"
v="$T/dev/$(basename "${!#}")"
case "$1" in
  list) n=0; for d in "$T"/dev/*; do n=$((n+1)); echo "   $n: Microsoft Basic Data $(cat "$d/name")   1.0 TB   $(basename "$d")"; done ;;
  info) [ -d "$v" ] || exit 1
    python3 - "$v" <<P
import plistlib,sys,os
g=lambda k: open(os.path.join(sys.argv[1],k)).read().rstrip("\n") if os.path.exists(os.path.join(sys.argv[1],k)) else ""
sys.stdout.buffer.write(plistlib.dumps(dict(VolumeName=g("name"),FilesystemName=g("fs"),MountPoint=g("native"),WritableVolume=g("writable")=="yes")))
P
    ;;
  unmount) rmdir "$(cat "$v/native")"; : > "$v/native" ;;
  mount) echo "$V/$(cat "$v/name")" > "$v/native"; mkdir -p "$V/$(cat "$v/name")" ;;
esac'
stub umount '
echo "umount $*" >> "$T/calls"
MP="${!#}" python3 - <<P
import os
p=os.environ["T"]+"/mounts"; l=open(p).read().splitlines(True)
open(p,"w").writelines(x for x in l if x.rsplit(" (",1)[0].endswith(" on "+os.environ["MP"]) is False)
P'
stub ntfsfix 'echo "ntfsfix $*" >> "$T/calls"; echo clean > "$T/dev/$(basename "${!#}")/windows"'
stub ntfs-3g '
echo "ntfs-3g $*" >> "$T/calls"
[ -d "$2" ] || exit 1
ro=""
case "$(cat "$T/dev/$(basename "$1")/windows")" in
  hibernated) echo "Windows is hibernated, refused to mount." >&2; ro=", read-only" ;;
  cached) echo "Metadata kept in Windows cache, refused to mount." >&2; ro=", read-only" ;;
  broken) echo "Failed to mount" >&2; exit 13 ;;
esac
echo "fuse-t:/$(basename "$2") on $2 (nfs, nodev, nosuid$ro)" >> "$T/mounts"'

export V="$T/Volumes"
for s in ntfs-mount ntfs-unmount; do
  sed -e "s#/usr/local/bin/#$T/bin/#" -e "s#^LOG=.*#LOG=\"$T/log\"#" -e "s#\"/Volumes/#\"$V/#g" \
    "$REPO/bin/$s" > "$T/$s"
done

reset() { rm -rf "$T/dev" "$V"; mkdir -p "$T/dev" "$V"; : > "$T/mounts"; : > "$T/calls"; }
volume() { # volume <node> <name> [windows state] — mounted read-only by macOS
  mkdir -p "$T/dev/$1" "$V/$2"
  printf '%s\n' "$2" > "$T/dev/$1/name"; echo NTFS > "$T/dev/$1/fs"
  echo "$V/$2" > "$T/dev/$1/native"; echo "${3:-clean}" > "$T/dev/$1/windows"
}
run() { PATH="$T/bin:$PATH" bash "$T/$@" > "$T/out" 2>&1; status=$?; }
# Same, with a terminal, typing the first argument.
run_tty() {
  local typed="$1"; shift
  TYPED="$typed" PATH="$T/bin:$PATH" python3 - "$T/$@" > "$T/out" 2>&1 <<'P'
import os,pty,sys
pid,fd=pty.fork()
if pid==0: os.execvp("bash",["bash"]+sys.argv[1:])
os.write(fd,os.environ["TYPED"].encode())
out=b""
while True:
    try: b=os.read(fd,4096)
    except OSError: break
    if not b: break
    out+=b
sys.stdout.write(out.decode()); sys.stdout.flush()
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid,0)[1]))
P
  status=$?
}
check() { # check <description> <command...>
  local what="$1"; shift
  if "$@"; then echo "ok    $what"; else
    echo "FAIL  $what"; sed 's/^/      | /' "$T/out" "$T/calls"; fails=$((fails + 1)); fi
}
called() { grep -qF -- "$1" "$T/calls"; }
not_called() { ! called "$1"; }
writable() { grep -F " on $V/$1 (" "$T/mounts" | grep -vq read-only; }
not_writable() { ! writable "$1"; }
exits() { [ "$status" -eq "$1" ]; }
says() { grep -qF -- "$1" "$T/out"; }

for name in Disk "Photos (2024)" "C++" "Data [A]" "a: b" "It's \$HOME"; do
  reset; volume disk8s1 "$name"; run ntfs-mount /dev/disk8s1
  check "mounts '$name'" writable "$name"
  check "  and succeeds" exits 0
  : > "$T/calls"; run ntfs-mount /dev/disk8s1
  check "  a second run leaves the mount alone" not_called umount
  run ntfs-unmount "$V/$name"
  check "  and it can be unmounted" test ! -s "$T/mounts"
  check "  after writing out pending data" called sync
done

reset; volume disk8s1 One; volume disk9s1 Two; run_tty $'n\nn\n' ntfs-mount
check "answering n to both mounts neither" not_called ntfs-3g
reset; volume disk8s1 One; volume disk9s1 Two; run_tty $'n\ny\n' ntfs-mount
check "answers go to the right volume: first stays" not_writable One
check "answers go to the right volume: second mounts" writable Two
reset; volume disk8s1 One; run ntfs-mount </dev/null
check "no answer means no" not_called ntfs-3g
reset; volume disk8s1 One; volume disk9s1 Two; run ntfs-mount -y </dev/null
check "-y mounts the first" writable One
check "-y mounts the second" writable Two
run ntfs-unmount -a
check "-a unmounts everything" test ! -s "$T/mounts"

reset; volume disk8s1 Disk; run ntfs-mount /dev/disk8s1
check "ntfsfix is not run on a normal drive" not_called ntfsfix

reset; volume disk8s1 Disk hibernated; run_tty $'clear\n' ntfs-mount /dev/disk8s1
check "hibernated Windows: never cleared" not_called ntfsfix
check "  not writable" not_writable Disk
check "  given back to macOS" called "diskutil mount /dev/disk8s1"
check "  reported as a failure" exits 1

reset; volume disk8s1 Disk cached; run ntfs-mount -y /dev/disk8s1 </dev/null
check "Fast Startup: -y does not clear it" not_called ntfsfix
check "  not writable" not_writable Disk
reset; volume disk8s1 Disk cached; run_tty $'\n' ntfs-mount /dev/disk8s1
check "Fast Startup: Enter leaves it read-only" not_called ntfsfix
reset; volume disk8s1 Disk cached; run_tty $'clear\n' ntfs-mount /dev/disk8s1
check "Fast Startup: cleared only when asked to" called "ntfsfix --clear-dirty /dev/disk8s1"
check "  then writable" writable Disk

reset; volume disk8s1 Backup; : > "$T/dev/disk8s1/native"
echo "/dev/disk5s1 on $V/Backup (apfs, local, journaled)" > "$T/mounts"; touch "$V/Backup/file"
run ntfs-mount /dev/disk8s1
check "another disk with the same name is not unmounted" not_called "umount"
check "  and it is reported" says "already used by something else"
reset; volume disk8s1 "Macintosh HD"; : > "$T/dev/disk8s1/native"; rmdir "$V/Macintosh HD"; ln -s / "$V/Macintosh HD"
run ntfs-mount /dev/disk8s1
check "a link with the same name is not used as a mount point" not_called ntfs-3g
reset; volume disk8s1 Disk; echo yes > "$T/dev/disk8s1/writable"; run ntfs-mount /dev/disk8s1
check "a volume another driver mounted is left alone" not_called unmount

reset; volume disk8s1 Disk; echo "../../etc" > "$T/dev/disk8s1/name"; run ntfs-mount /dev/disk8s1
check "a name with slashes can't leave /Volumes" writable disk8s1
reset; volume disk8s1 Disk; echo ExFAT > "$T/dev/disk8s1/fs"; run ntfs-mount /dev/disk8s1
check "only NTFS is touched" not_called ntfs-3g
reset; volume disk8s1 Disk broken; run ntfs-mount /dev/disk8s1
check "a failed mount is reported" exits 1
check "  and the volume given back to macOS" called "diskutil mount /dev/disk8s1"
reset; run ntfs-unmount "$V/Nothing"
check "unmounting something not mounted is an error" exits 1

echo
if [ "$fails" -eq 0 ]; then echo "All passed."; else echo "$fails failed."; exit 1; fi
