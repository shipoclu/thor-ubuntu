#!/bin/bash
# Flash the verified compact hybrid image to the original SanDisk fast stick.
set -euo pipefail
[[ $# == 2 ]] || { echo "Usage: $0 /absolute/path/verified.img /dev/diskN" >&2; exit 2; }
image=$1
disk=$2
[[ $image == /* && -f $image && ! -L $image && -f $image.verified &&
   $(stat -f %z "$image") == 68719476736 ]]
[[ $disk =~ ^/dev/disk[0-9]+$ ]]
reader=/dev/r${disk#/dev/}
[[ -c $reader ]]

get() {
    /usr/bin/plutil -extract "$2" raw -o - - <<<"$1"
}

verify_target() {
    local disk_info part_info
    disk_info=$(/usr/sbin/diskutil info -plist "$disk")
    part_info=$(/usr/sbin/diskutil info -plist "${disk}s1")
    [[ $(get "$disk_info" WholeDisk) == true &&
       $(get "$disk_info" Internal) == false &&
       $(get "$disk_info" BusProtocol) == USB &&
       $(get "$disk_info" MediaName) == 'Extreme Pro DDE1' &&
       $(get "$disk_info" TotalSize) == 500107862016 &&
       $(get "$part_info" DiskUUID) == 55CD0C7D-A0C6-40C1-AEF8-D58E447556F1 ]]
}

verify_target
/usr/bin/sudo -v
/usr/sbin/diskutil unmountDisk "$disk"
verify_target
# Keep one raw device handle open so Disk Arbitration cannot claim it between
# clearing the old physical backup GPT and writing the compact image.
/usr/bin/sudo /bin/bash -s -- "$image" "$reader" 976773104 <<'WRITE_IMAGE'
set -euo pipefail
exec 3<>"$2"
/bin/dd if=/dev/zero bs=512 seek="$3" count=64 >&3
/usr/bin/perl -e 'defined sysseek(STDOUT, 0, 0) or die "Rewind raw disk: $!\n"' >&3
/bin/dd if="$1" bs=8m status=progress >&3
exec 3>&-
WRITE_IMAGE
/bin/sync
/usr/sbin/diskutil eject "$disk"
