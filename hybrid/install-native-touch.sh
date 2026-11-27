#!/bin/bash
# Add native Thor contacts to the Ubuntu viewer without disabling its mouse input.
set -euo pipefail
[[ $EUID == 0 && $# == 2 && -d $1 && -x $2 ]]
payload=$(dirname "$0")
root=${1%/}
kit=$root/opt/xnulinux/thor-host-dual-restore
firmware=$root/usr/lib/firmware/xnu/kc-hid-active-928b105eff08.bin
printf '%s  %s\n' 928b105eff081fb59e35f51e3bf1689ac02dc7658745c54018b19d119faa0bca "$firmware" |
    sha256sum -c
[[ -d $kit && -f $kit/launch && -f $kit/dual-lvm1.conf ]]
tmp=$(mktemp -d "$kit/.native-touch.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
python3 - "$kit" "$tmp" <<'PY'
from pathlib import Path
import re
import sys

source, target = map(Path, sys.argv[1:])
launch = (source / "launch").read_text()
profile = (source / "dual-lvm1.conf").read_text()
touch = '/etc/systemd/system/xnulinux-thor-multitouch.service'
boot_actions = (
    ('  stop) exec bash "$boot" stop;;',
     '  stop)\n    if [[ -f ' + touch + ' ]]; then sudo -n systemctl stop xnulinux-thor-multitouch; fi\n'
     '    exec bash "$boot" stop;;'),
    ('[[ -S /run/xnulinux-thor-frames.sock && -S /run/xnulinux-thor-frames-lower.sock ]]',
     '[[ -S /run/xnulinux-thor-frames.sock && -S /run/xnulinux-thor-frames-lower.sock ]]\n'
     'if [[ $(uname -r) == 7.2.0-ayn-thor-lvm1 ]]; then sudo -n systemctl start xnulinux-thor-multitouch; fi'),
)
for old, new in boot_actions:
    if launch.count(new) == 1:
        continue
    if launch.count(old) != 1:
        raise SystemExit("Unknown hybrid launcher")
    launch = launch.replace(old, new)
updates = (
    "IMAGE=xnu/kc-hid-active-928b105eff08.bin\n"
    'BOOTARGS="$BOOTARGS xnu_multitouch=1"\n'
)
if updates not in profile:
    if re.search(r'(?m)^(IMAGE|BOOTARGS)=', profile):
        raise SystemExit("Unknown hybrid guest display profile")
    profile = profile.rstrip() + "\n" + updates
(target / "launch").write_text(launch)
(target / "dual-lvm1.conf").write_text(profile)
PY
bash -n "$tmp/launch"
bash -n "$tmp/dual-lvm1.conf"
chmod 0755 "$tmp/launch"
chmod 0644 "$tmp/dual-lvm1.conf"
install -m 0755 "$2" "$kit/thor-multitouch"
install -Dm 0644 "$payload/xnulinux-thor-multitouch.service" "$root/etc/systemd/system/xnulinux-thor-multitouch.service"
mv -T -- "$tmp/dual-lvm1.conf" "$kit/dual-lvm1.conf"
mv -T -- "$tmp/launch" "$kit/launch"
