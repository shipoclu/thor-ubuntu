#!/usr/bin/env bash
set -euo pipefail
umask 022

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
kernel=${1:?Usage: build.sh path-to-kernel-artifacts [work-directory]}
work_parent=${2:-/var/tmp}
out="$here/out"
image="$out/ubuntu-26.04.1-ayn-thor-arm64.img"
base=ubuntu-base-26.04.1-base-arm64.tar.gz
release=${THOR_KERNEL_RELEASE:-7.2.0-ayn-thor}

[[ $(uname -m) == aarch64 && $EUID == 0 ]] || {
    echo 'Use a root shell in an ARM64 Linux VM with loop devices enabled.' >&2
    exit 1
}
mkdir -p "$out" "$work_parent"
[[ ! -e "$image" ]] || {
    echo 'Move the existing image aside before rebuilding.' >&2
    exit 1
}
for input in "$kernel/"{Image,qcs8550-ayn-thor.dtb,kernel.config,modules.tar.gz} \
    "$here/downloads/"{"$base",thor-firmware.tar.gz}; do
    test -s "$input"
done
(
    cd "$here/downloads"
    printf '%s  %s\n' 5a1906794ced63a71a8119c3f211ef5f0bbe0a243001b4bbd41fdf80c5b219fd "$base" | sha256sum -c -
)

work=$(mktemp -d "$work_parent/thor-ubuntu.XXXXXXXX")
root="$work/root"
esp="$work/esp"
disk="$work/disk.img"
loop=
cleanup() {
    if mountpoint -q "$root"; then umount -R "$root"; fi
    if mountpoint -q "$esp"; then umount "$esp"; fi
    if [[ -n "$loop" ]]; then losetup -d "$loop"; fi
    rm -rf -- "$work"
}
trap cleanup EXIT
mkdir "$root" "$esp"
truncate -s 8G "$disk"
sfdisk "$disk" <<'PARTITIONS'
label: gpt
unit: sectors

start=2048, size=524288, type=U, name="Thor boot"
type=L, name="Ubuntu root"
PARTITIONS

make_block_node() {
    local node=$1 major minor
    for attempt in {1..30}; do
        [[ -r "/sys/class/block/${node##*/}/dev" ]] && break
        sleep 0.1
    done
    IFS=: read -r major minor <"/sys/class/block/${node##*/}/dev"
    if [[ ! -b "$node" ]]; then mknod "$node" b "$major" "$minor"; fi
}
# The container's /dev can omit unused loops and newly scanned partitions.
for minor in {0..15}; do
    if [[ ! -b "/dev/loop$minor" ]]; then mknod "/dev/loop$minor" b 7 "$minor"; fi
done
loop=$(losetup --find --show --partscan "$disk")
for part in 1 2; do
    make_block_node "${loop}p$part"
done
boot_part="${loop}p1"
root_part="${loop}p2"
mkfs.vfat -F 32 -n THORBOOT "$boot_part"
mkfs.ext4 -F -L THORUBUNTU "$root_part"
root_uuid=$(blkid -s UUID -o value "$root_part")
esp_uuid=$(blkid -s UUID -o value "$boot_part")
mount "$root_part" "$root"
mount "$boot_part" "$esp"
tar --numeric-owner -xzf "$here/downloads/$base" -C "$root"
mkdir -p "$root/usr/lib/firmware" "$root/boot/efi"
tar --no-same-owner -xzf "$here/downloads/thor-firmware.tar.gz" -C "$root/usr/lib/firmware"
tar --numeric-owner -xzf "$kernel/modules.tar.gz" -C "$root"
test -d "$root/lib/modules/$release" || {
    echo "Kernel modules do not match THOR_KERNEL_RELEASE=$release" >&2
    exit 1
}
install -m 0644 "$kernel/Image" "$root/boot/vmlinuz-$release"
install -m 0644 "$kernel/kernel.config" "$root/boot/config-$release"
if [[ -s "$kernel/System.map" ]]; then
    install -m 0644 "$kernel/System.map" "$root/boot/System.map-$release"
fi
printf 'UUID=%s / ext4 defaults 0 1\nUUID=%s /boot/efi vfat umask=0077 0 2\n' \
    "$root_uuid" "$esp_uuid" >"$root/etc/fstab"
printf 'thor-ubuntu\n' >"$root/etc/hostname"
printf '127.0.0.1 localhost\n127.0.1.1 thor-ubuntu\n::1 localhost ip6-localhost ip6-loopback\n' >"$root/etc/hosts"

# Package installation uses the build VM's DNS and device namespace.
rm -f "$root/etc/resolv.conf"
cp -L /etc/resolv.conf "$root/etc/resolv.conf"
printf '#!/bin/sh\nexit 101\n' >"$root/usr/sbin/policy-rc.d"
chmod +x "$root/usr/sbin/policy-rc.d"
mount -t proc proc "$root/proc"
mount --rbind /dev "$root/dev"
mount --make-rslave "$root/dev"
run() { chroot "$root" "$@"; }
run apt-get update
run env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ubuntu-minimal systemd-sysv systemd-resolved libpam-systemd dbus-user-session \
    udev initramfs-tools kmod sudo openssh-server lvm2 thin-provisioning-tools \
    network-manager iw wpasupplicant wireless-regdb e2fsprogs zstd alsa-ucm-conf
"$here/audio/install.sh" "$root"
run useradd -m -s /bin/bash -G sudo ubuntu
printf 'ubuntu:xnulinux\n' | run chpasswd
mkdir -p "$root/etc/ssh/sshd_config.d" "$root/etc/systemd/system/ssh.service.d"
printf 'PermitRootLogin no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n' \
    >"$root/etc/ssh/sshd_config.d/00-thor.conf"
cat >"$root/etc/systemd/system/thor-ssh-hostkeys.service" <<'UNIT'
[Unit]
Description=Generate SSH host keys on this installation
Before=ssh.service
[Service]
Type=oneshot
ExecStart=/usr/bin/ssh-keygen -A
UNIT
cat >"$root/etc/systemd/system/ssh.service.d/hostkeys.conf" <<'UNIT'
[Unit]
Requires=thor-ssh-hostkeys.service
After=thor-ssh-hostkeys.service
UNIT
rm -f "$root"/etc/ssh/ssh_host_*_key "$root"/etc/ssh/ssh_host_*_key.pub
install -d "$root/etc/netplan"
cat >"$root/etc/netplan/01-thor.yaml" <<'NETPLAN'
network:
  version: 2
  renderer: NetworkManager
NETPLAN
chmod 0600 "$root/etc/netplan/01-thor.yaml"
run systemctl --root=/ enable NetworkManager.service systemd-resolved.service ssh.service
run systemctl --root=/ disable ssh.socket
run systemctl --root=/ set-default multi-user.target

printf 'qcom_q6v5_pas\n' >>"$root/etc/initramfs-tools/modules"
printf 'FSTYPE=ext4\n' >"$root/etc/initramfs-tools/conf.d/thor-root"
cat >"$root/etc/initramfs-tools/hooks/thor-firmware" <<'HOOK'
#!/bin/sh
set -eu
case "${1:-}" in prereqs) exit 0 ;; esac
. /usr/share/initramfs-tools/hook-functions
for name in \
    qcom/sm8550/ayn/thor/adsp.mbn qcom/sm8550/ayn/thor/adsp_dtb.mbn \
    qcom/sm8550/a740_zap.mbn qcom/a740_sqe.fw qcom/gmu_gen70200.bin \
    regulatory.db regulatory.db.p7s; do
    if [ ! -e "$DESTDIR/usr/lib/firmware/$name" ]; then
        copy_file firmware "/usr/lib/firmware/$name"
    fi
done
HOOK
chmod +x "$root/etc/initramfs-tools/hooks/thor-firmware"
cat >"$root/etc/initramfs-tools/hooks/thor-thin-check" <<'HOOK'
#!/bin/sh
set -eu
case "${1:-}" in prereqs) echo lvm2; exit 0;; esac
. /usr/share/initramfs-tools/hook-functions
copy_exec /usr/sbin/thin_check
HOOK
chmod +x "$root/etc/initramfs-tools/hooks/thor-thin-check"
run depmod -a "$release"
run mkinitramfs -o "/boot/initrd.img-$release" "$release"
run apt-get clean
rm -f "$root/usr/sbin/policy-rc.d" "$root/etc/resolv.conf"
ln -s /run/systemd/resolve/stub-resolv.conf "$root/etc/resolv.conf"
truncate -s 0 "$root/etc/machine-id"

mkdir -p "$esp/loader/entries" "$esp/dtbs"
install -m 0644 "$kernel/Image" "$esp/Image"
install -m 0644 "$kernel/qcs8550-ayn-thor.dtb" "$esp/dtbs/"
install -m 0644 "$root/boot/initrd.img-$release" "$esp/initrd.img"
cat >"$esp/loader/entries/ubuntu.conf" <<ENTRY
title Ubuntu 26.04.1 LTS (AYN Thor)
version $release
linux /Image
initrd /initrd.img
devicetree /dtbs/qcs8550-ayn-thor.dtb
options root=UUID=$root_uuid rootfstype=ext4 rw rootwait console=tty0 fw_devlink.strict=1
ENTRY

cmp "$esp/Image" "$kernel/Image"
cmp "$esp/dtbs/qcs8550-ayn-thor.dtb" "$kernel/qcs8550-ayn-thor.dtb"
cmp "$esp/initrd.img" "$root/boot/initrd.img-$release"
run dpkg --print-architecture
run lsinitramfs "/boot/initrd.img-$release" >"$work/initramfs-files"
for required in 'qcom_q6v5_pas\.ko' 'thor/adsp\.mbn' 'thor/adsp_dtb\.mbn' '(^|/)lvm$' '(^|/)thin_check$' '69-lvm\.rules$'; do
    grep -Eq "$required" "$work/initramfs-files"
done
test -L "$root/sbin/init"
sync
umount -R "$root"
umount "$esp"
fsck.fat -n "$boot_part"
e2fsck -fn "$root_part"
losetup -d "$loop"
loop=
sfdisk --verify "$disk"
cp --sparse=always "$disk" "$image.partial"
mv "$image.partial" "$image"
(cd "$out" && sha256sum "${image##*/}" > SHA256SUMS)
