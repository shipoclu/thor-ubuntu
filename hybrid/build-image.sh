#!/usr/bin/env bash
# Run inside the ARM64 Linux staging VM. The only writable disk is a new file.
set -euo pipefail
export LC_ALL=C
umask 077
[[ $EUID == 0 && $# == 2 && $(uname -m) == aarch64 ]]
repo=$(realpath "$1")
output=$(realpath "$2")
hybrid=$repo/thor-ubuntu/hybrid
seed=${THOR_GUEST_SEED_DIR:-$output/guest-seed}
kernel=${THOR_KERNEL_ARTIFACTS:-$repo/thor-kernel/artifacts-lvm1}
modules=${THOR_XNULINUX_MODULES:-$output/xnulinux-modules}
image_bytes=68719476736
vg=thorhybrid
release=7.2.0-ayn-thor-lvm1
image=$output/ayn-thor-ubuntu-hybrid-64g.img
[[ ! -e $image && -d $output && -s $seed/mac.img && ! -e /dev/$vg &&
   -x $output/display-layout && -x $output/thor-multitouch &&
   -s $output/touch-lab.zip && -s $output/firefox.zip &&
   -s $modules/fki.ko && -s $modules/xnu.ko ]]
if vgs --noheadings -o vg_name | awk '{$1=$1; print}' | grep -Fxq "$vg"; then
    echo "Volume group $vg already visible" >&2
    exit 1
fi
work=$(mktemp -d /var/tmp/thor-hybrid-build.XXXXXXXX)
loop= pv=
cleanup() {
    if mountpoint -q "$work/root"; then umount "$work/root" || return; fi
    if [[ -n $pv ]]; then vgchange --devices "$pv" -an "$vg" >/dev/null || return; fi
    if [[ -n $loop ]]; then losetup -d "$loop"; fi
}
trap cleanup EXIT
mkdir "$work/root"
truncate -s "$image_bytes" "$work/image"
loop=$(losetup --find --show --sector-size 512 --partscan "$work/image")
printf '%s\n' 'label: gpt' 'unit: sectors' '' \
    'start=2048, size=262144, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name="Thor Boot"' \
    'start=264192, type=linux-lvm, name="Thor Hybrid LVM"' | sfdisk "$loop"
udevadm settle
boot_part=${loop}p1
pv=${loop}p2
for part in "$boot_part" "$pv"; do
    [[ -b $part && $(lsblk -dn -o PKNAME "$part") == "${loop##*/}" ]]
done
mkfs.vfat -F 32 -n THORBOOT "$boot_part"
pvcreate --devices "$pv" "$pv"
vgcreate --devices "$pv" "$vg" "$pv"
lvcreate --devices "$pv" -L 16G -n ubuntu "$vg"
lvcreate --devices "$pv" -L 45G --poolmetadatasize 128M --chunksize 128K -T "$vg/guests"
lvcreate --devices "$pv" -V 48G -T "$vg/guests" -n macos
root_device=/dev/$vg/ubuntu
guest_device=/dev/$vg/macos
udevadm settle
mkfs.ext4 -F -L THORHYBRID "$root_device"
root_uuid=$(blkid -s UUID -o value "$root_device")
guest_uuid=$(lvs --devices "$pv" --noheadings -o lv_uuid "$guest_device" | xargs)

# Preserve the original Apple GPT geometry. A fresh thin volume reads as zero
# beyond its mapped chunks, so skipping zero input blocks also saves pool space.
. "$seed/mac.conf"
guest_bytes=$(stat -c %s "$seed/mac.img")
(( guest_bytes > 0 && guest_bytes % 512 == 0 && guest_bytes <= $(blockdev --getsize64 "$guest_device") ))
python3 "$hybrid/runtime/guest-lv.py" seed "$seed/mac.img" "$ROOT_UUID" "$BOOT_UUID" > "$work/macos.identity.json"
dd if="$seed/mac.img" of="$guest_device" bs=1M conv=sparse,fsync status=progress
cmp -n "$guest_bytes" "$seed/mac.img" "$guest_device"
python3 "$hybrid/runtime/guest-lv.py" check "$guest_device" "$ROOT_UUID" "$BOOT_UUID" \
    --identity "$work/macos.identity.json" --lv-uuid "$guest_uuid"
lvs --devices "$pv" -o lv_name,segtype,lv_size,data_percent,metadata_percent "$vg"

echo 'Waiting for the verified Ubuntu root archive.'
for _ in $(seq 1 720); do
    [[ ! -s $output/root.tar.zst ]] || break
    sleep 5
done
[[ -s $output/root.tar.zst ]]
root=$work/root
mount "$root_device" "$root"
tar --numeric-owner --xattrs --xattrs-include='*' --acls -I zstd -xf "$output/root.tar.zst" -C "$root"
[[ -x $root/usr/sbin/gdm3 && -f $root/home/ubuntu/.config/systemd/user/xnulinux-view-thor.service ]]
"$hybrid/reset-cloned-credentials.sh" "$root"
printf 'UUID=%s / ext4 defaults 0 1\n' "$root_uuid" > "$root/etc/fstab"
rm -f "$root/etc/lvm/devices/system.devices"
install -d -m 0755 "$root/etc/xnulinux" "$root/opt/xnulinux/modules/$release"
install -m 0644 "$work/macos.identity.json" "$root/etc/xnulinux/hybrid-macos.json"
install -m 0644 "$seed/mac.conf" "$root/etc/xnulinux/hybrid-macos.conf"
install -m 0644 "$modules/"{xnu,fki}.ko "$root/opt/xnulinux/modules/$release/"
kit=$root/opt/xnulinux/thor-host-dual-restore
"$repo/thor-ubuntu/hybrid/install-guest-recovery.sh" "$root" "$output/display-layout"
base=$(find "$root/opt/xnulinux" -maxdepth 1 -type d -name 'thor-dual-2149246143a8b58f206430fd664955e8cf12d533624be441f51de2d12b9dbbe2')
test -d "$base/scripts"
install -m 0755 "$hybrid/runtime/guest-lv.py" "$base/scripts/guest-lv.py"
install -m 0755 "$hybrid/runtime/xnulinux-boot.sh" "$base/scripts/xnulinux-boot.sh"
modinfo -p "$root/opt/xnulinux/modules/$release/xnu.ko" | grep -q '^disk_fd:'
cat >> "$kit/dual-lvm1.conf" <<PROFILE
DISK=$guest_device
MAC_CONFIG=/etc/xnulinux/hybrid-macos.conf
GUEST_LV_UUID=$guest_uuid
GUEST_DISK_IDENTITY=/etc/xnulinux/hybrid-macos.json
PROFILE
python3 "$repo/thor-ubuntu/hybrid/configure.py" "$root" "$guest_bytes"
"$repo/thor-ubuntu/hybrid/install-native-touch.sh" "$root" "$output/thor-multitouch"
"$repo/thor-ubuntu/hybrid/install-desktop-launchers.sh" "$root"
python3 "$repo/thor-ubuntu/hybrid/install-viewer-hotkey.py" "$root"
install -Dm 0755 "$hybrid/runtime/expand-usb.py" "$root/usr/local/sbin/thor-expand-usb"
python3 - "$root/etc/xnulinux/appliance-pv.json" "$image_bytes" \
    "$(blkid -s PTUUID -o value "$loop")" "$(blkid -s PARTUUID -o value "$pv")" \
    "$(blkid -s PARTUUID -o value "$boot_part")" "$(pvs --devices "$pv" --noheadings -o pv_uuid "$pv" | xargs)" \
    "$(vgs --devices "$pv" --noheadings -o vg_uuid "$vg" | xargs)" \
    "$(lvs --devices "$pv" --noheadings -o lv_uuid "$root_device" | xargs)" "$root_uuid" "$guest_uuid" <<'PY'
import json
import sys
path, size, *values = sys.argv[1:]
keys = ('disk_guid', 'partition_guid', 'config_partition_guid', 'pv_uuid', 'vg_uuid',
        'root_lv_uuid', 'root_fs_uuid', 'guest_lv_uuid')
assert len(keys) == len(values) and all(values)
with open(path, 'x') as out:
    json.dump({'version': 1, 'image_bytes': int(size), **dict(zip(keys, values))}, out, indent=2)
    out.write('\n')
PY
"$root/usr/local/sbin/thor-expand-usb" --fixture-root "$root" --check-only
test -f "$root/boot/initrd.img-$release"
mkdir -p "$output/rocknix-sd/loader/entries" "$output/rocknix-sd/thor-ubuntu-hybrid"
install -m 0644 "$kernel/Image" "$kernel/qcs8550-ayn-thor.dtb" "$output/rocknix-sd/thor-ubuntu-hybrid/"
install -m 0644 "$root/boot/initrd.img-$release" "$output/rocknix-sd/thor-ubuntu-hybrid/initrd.img"
cat > "$output/rocknix-sd/loader/entries/linux-thor-ubuntu-hybrid.conf" <<ENTRY
title Ubuntu 26.04.1 (Thor Hybrid USB)
version $release
linux /thor-ubuntu-hybrid/Image
initrd /thor-ubuntu-hybrid/initrd.img
devicetree /thor-ubuntu-hybrid/qcs8550-ayn-thor.dtb
options root=UUID=$root_uuid rootfstype=ext4 rw rootwait gpt console=tty0 fw_devlink.strict=1 cma=6144M@0x8c0000000-0xbec000000
ENTRY
sync -f "$root"
umount "$root"
e2fsck -fn "$root_device"
sgdisk -v "$loop"
vgchange --devices "$pv" -an "$vg"
pv=
losetup -d "$loop"
loop=
cp --sparse=always "$work/image" "$image.in-progress"
chmod 0600 "$image.in-progress"
[[ $(stat -c %s "$image.in-progress") == "$image_bytes" ]]
mv -T "$image.in-progress" "$image"
rm -f "$work/image"
printf 'THOR_HYBRID_IMAGE_READY %s\n' "$image"
