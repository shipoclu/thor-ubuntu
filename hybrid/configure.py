#!/usr/bin/env python3
"""Adapt the cloned Ubuntu dual-screen launcher to use the enrolled thin LV."""

import re
import shutil
import sys
from pathlib import Path

root = Path(sys.argv[1])
guest_bytes = int(sys.argv[2])
launch = root / "opt/xnulinux/thor-host-dual-restore/launch"
script = launch.read_text()

# Ubuntu has had both a single-size guard and a two-size restore guard.
size_check = re.compile(
    r'(?m)^(?:\[\[ \$\(stat -c %s /var/tmp/mac\.img\).*?\n'
    r'|case \$\(stat -c %s /var/tmp/mac\.img\) in\n[\s\S]*?^esac\n)'
)
script, replaced = size_check.subn(
    '# xnulinux-boot.sh has validated the enrolled macOS LV and its Apple GPT.\n',
    script,
)
if replaced != 1:
    raise SystemExit("Unknown Ubuntu image size guard")
original = '    [[ $(cat /sys/module/xnu/parameters/disk) == /var/tmp/mac.img ]]'
if script.count(original) != 1:
    raise SystemExit("Unknown Ubuntu active disk guard")
script = script.replace(
    original,
    f'    [[ $(cat /sys/module/xnu/parameters/disk_bytes) == {guest_bytes} ]]',
)
active_check = re.compile(r'(?m)^if \[\[ ! -d /sys/module/xnu \]\]; then\n    bash "\$boot"\nelse\n([\s\S]*?)^fi\n')
match = active_check.search(script)
if match is None or script.count('bash "$boot" --check\n') != 1:
    raise SystemExit("Unknown Ubuntu guest checks")
checks = match[1]
script = script[:match.start()] + 'if [[ ! -d /sys/module/xnu ]]; then bash "$boot"; fi\n' + script[match.end():]
script = script.replace(
    'bash "$boot" --check\n',
    'if [[ -d /sys/module/xnu ]]; then\n' + checks + 'else\n    bash "$boot" --check\nfi\n',
)
launch.write_text(script)

snapshot = root / "usr/local/sbin/thor-macos-snapshot"
snapshot.parent.mkdir(parents=True, exist_ok=True)
shutil.copy2(Path(__file__).with_name("thor-macos-snapshot"), snapshot)
