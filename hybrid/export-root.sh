#!/usr/bin/env bash
# Run as root on the source Ubuntu install. Redirect stdout to a private archive.
set -euo pipefail
[[ $EUID == 0 && $# == 1 && $(findmnt -n -o UUID /) == "$1" ]]
cd /
shopt -s nullglob dotglob
viewer=./var/tmp/thor-dual-view.sXFZmWuZ
transfer=./var/tmp/xnulinux-msm.SHcgf1u6
[[ -d $viewer && -d $transfer ]]
excludes=(
    './proc/*' './sys/*' './dev/*' './tmp/*' './run/*'
    ./home/ubuntu/.ssh ./root/.ssh
    ./home/ubuntu/.local/share/keyrings ./root/.local/share/keyrings
    ./home/ubuntu/.config/NetworkManager ./root/.config/NetworkManager
    './home/*/.*history' './root/.*history'
    './etc/ssh/ssh_host_*'
    ./etc/shadow ./etc/shadow- ./etc/security/opasswd ./etc/security/opasswd.old
    ./etc/NetworkManager/system-connections ./var/lib/NetworkManager
    ./var/lib/iwd ./var/lib/connman
    './etc/netplan/*.yaml' './etc/netplan/*.yml' './etc/wpa_supplicant/*.conf'
    './var/cache/apt/archives/*.deb' ./var/log/journal ./var/lib/systemd/coredump
    ./home/ubuntu/.cache ./swapfile ./swap.img
)
for path in ./var/tmp/*; do
    [[ $path == "$viewer" || $path == "$transfer" ]] || excludes+=("$path")
done
args=()
for pattern in "${excludes[@]}"; do args+=(--exclude="$pattern"); done
set +e
tar --one-file-system --numeric-owner --sparse --xattrs --xattrs-include='*' --acls \
    --warning=no-file-changed "${args[@]}" -cpf - . | zstd -q -T2 -3
status=("${PIPESTATUS[@]}")
set -e
# GNU tar reports a changed file on a live root as status 1.
[[ ${status[0]} -le 1 && ${status[1]} == 0 ]]
