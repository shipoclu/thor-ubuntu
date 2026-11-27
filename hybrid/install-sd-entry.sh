#!/bin/bash
# Run as the Ubuntu user on the Thor. Read the verified boot payload from stdin.
set -euo pipefail
sd=/run/media/ubuntu/ROCKNIX
read -r target source type uuid < <(findmnt -T "$sd" -n -o TARGET,SOURCE,FSTYPE,UUID)
[[ $target == "$sd" && $source == /dev/mmcblk0p1 && $type == vfat && $uuid == 442E-942D ]]
stage=$(mktemp -d /var/tmp/thor-hybrid-sd.XXXXXXXX)
trap 'rm -rf -- "$stage"' EXIT
tar -xf - -C "$stage" --no-same-owner --no-same-permissions
directory=thor-ubuntu-hybrid
entry=loader/entries/linux-thor-ubuntu-hybrid.conf
[[ -s "$stage/$entry" && -d "$sd/loader/entries" ]]
grep -Fxq 'title Ubuntu 26.04.1 (Thor Hybrid USB)' "$stage/$entry"
for file in Image initrd.img qcs8550-ayn-thor.dtb; do
    [[ -f "$stage/$directory/$file" && -s "$stage/$directory/$file" && ! -L "$stage/$directory/$file" ]]
done
mkdir -p "$sd/$directory"
for file in Image initrd.img qcs8550-ayn-thor.dtb; do
    cp "$stage/$directory/$file" "$sd/$directory/$file.new"
    cmp "$stage/$directory/$file" "$sd/$directory/$file.new"
    mv -T "$sd/$directory/$file.new" "$sd/$directory/$file"
done
sync -f "$sd"
if [[ -e "$sd/$entry" ]]; then
    cmp "$stage/$entry" "$sd/$entry"
else
    cp "$stage/$entry" "$sd/$entry.new"
    cmp "$stage/$entry" "$sd/$entry.new"
    mv -T "$sd/$entry.new" "$sd/$entry"
fi
sync -f "$sd"
echo 'THOR_HYBRID_ROCKNIX_ENTRY_READY'
