#!/bin/bash
set -euo pipefail
[[ $EUID == 0 && $# == 1 && -d $1 ]]
root=${1%/}
kit=$root/opt/xnulinux/thor-host-dual-restore
source=$(dirname "$0")/desktop
desktop=$root/home/ubuntu/Desktop
[[ -x $kit/launch && -d $desktop && ! -L $desktop ]]
install -d -m 0755 "$kit/desktop"
install -m 0755 "$source/session" "$source/trust" "$kit/desktop/"
for name in start-macos.desktop stop-macos.desktop; do
    install -m 0644 "$source/$name" "$kit/desktop/$name"
    install -o 1000 -g 1000 -m 0755 "$source/$name" "$desktop/$name"
done
install -Dm 0644 "$source/trust-xnulinux-launchers.desktop" \
    "$root/etc/xdg/autostart/trust-xnulinux-launchers.desktop"
