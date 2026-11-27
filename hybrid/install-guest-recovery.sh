#!/bin/bash
# Install the native-mode preflight and keep basic input until the router is ready.
set -euo pipefail
[[ $EUID == 0 && $# == 2 && -d $1 && -x $2 ]]
payload=$(dirname "$0")
kit=${1%/}/opt/xnulinux/thor-host-dual-restore
[[ -d $kit && -f $kit/launch && ! -L $kit/launch ]]
tmp=$(mktemp -d "$kit/.guest-recovery.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
python3 - "$kit/launch" "$tmp/launch" <<'PY'
from pathlib import Path
import sys

source, destination = map(Path, sys.argv[1:])
text = source.read_text()
old = 'if [[ $mode == legacy ]]; then touch "$view/upper-legacy-input"; else rm -f -- "$view/upper-legacy-input"; fi'
new = '# Start with a working pointer until guest-ready confirms tagged input.\ntouch "$view/upper-legacy-input"'
if text.count(old) == 1:
    text = text.replace(old, new)
elif text.count(new) != 1:
    raise SystemExit("Unknown viewer input setup")
destination.write_text(text)
PY
bash -n "$tmp/launch"
chmod 0755 "$tmp/launch"
install -m 0755 "$2" "$tmp/display-layout"
install -m 0755 "$payload/guest-session.sh" "$tmp/guest-session.sh"
install -m 0755 "$payload/guest-ready" "$tmp/guest-ready"
install -m 0644 "$(dirname "$2")/touch-lab.zip" "$tmp/touch-lab.zip"
install -m 0644 "$(dirname "$2")/firefox.zip" "$tmp/firefox.zip"
for file in display-layout touch-lab.zip firefox.zip guest-session.sh launch guest-ready; do
    mv -T -- "$tmp/$file" "$kit/$file"
done
