#!/usr/bin/env bash
# Reset authentication and saved network state on the mounted image root.
set -euo pipefail
[[ $EUID == 0 && $# == 1 ]]
root=$(realpath "$1")
[[ $root != / && -x $root/usr/sbin/chpasswd ]]
mountpoint -q "$root"

for home in "$root/root" "$root/home/ubuntu"; do
    rm -rf -- "$home/.ssh" "$home/.local/share/keyrings" "$home/.config/NetworkManager"
    rm -f -- "$home"/.{bash_history,zsh_history,lesshst} "$home/.local/share/fish/fish_history"
done
rm -f -- "$root"/etc/ssh/ssh_host_* "$root"/etc/wpa_supplicant/*.conf
rm -rf -- "$root/etc/NetworkManager/system-connections" "$root/var/lib/NetworkManager" \
    "$root/var/lib/iwd" "$root/var/lib/connman"
install -d -m 0700 "$root/etc/NetworkManager/system-connections" "$root/var/lib/NetworkManager"
rm -f -- "$root"/etc/netplan/*.yaml "$root"/etc/netplan/*.yml
install -d "$root/etc/netplan"
install -m 0600 /dev/null "$root/etc/netplan/01-thor.yaml"
cat >"$root/etc/netplan/01-thor.yaml" <<'NETPLAN'
network:
  version: 2
  renderer: NetworkManager
NETPLAN

install -d "$root/etc/ssh/sshd_config.d"
printf 'PermitRootLogin no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n' \
    >"$root/etc/ssh/sshd_config.d/00-thor.conf"
test -f "$root/etc/systemd/system/ssh.service.d/hostkeys.conf"
test -f "$root/etc/systemd/system/thor-ssh-hostkeys.service"
truncate -s 0 "$root/etc/machine-id"
if [[ ! -f $root/etc/shadow ]]; then chroot "$root" /usr/sbin/pwconv; fi
printf 'ubuntu:xnulinux\n' | chroot "$root" /usr/sbin/chpasswd
rm -f -- "$root/etc/shadow-" "$root/etc/security/opasswd" "$root/etc/security/opasswd.old"
