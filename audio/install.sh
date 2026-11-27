#!/usr/bin/env bash
# Install the SM8550 Thor files from ROCKNIX's 0005_Add-AYN-Thor.patch.
set -euo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=${1:-/}
ucm="$root/usr/share/alsa/ucm2"
profile=AYN/Thor
test -f "$ucm/lib/card-init.conf" || { echo 'Install alsa-ucm-conf first.' >&2; exit 1; }
test -s "$root/usr/lib/firmware/qcom/sm8550/ayn/thor/aw883xx_acf.bin" || {
    echo 'The Thor AW88166 board firmware is missing.' >&2
    exit 1
}
for path in "$profile/AYN-Thor.conf" "$profile/HiFi.conf" conf.d/sm8550/{AYN-Thor,ayn-AYNThor-}.conf; do
    src="$here/ucm2/$path"
    dest="$ucm/$path"
    if [[ -e "$dest" || -L "$dest" ]]; then
        if [[ -L "$src" && -L "$dest" && $(readlink "$src") == "$(readlink "$dest")" ]]; then continue; fi
        if [[ ! -L "$src" && ! -L "$dest" ]] && cmp -s "$src" "$dest"; then continue; fi
        echo "Existing ALSA configuration differs at $dest" >&2
        exit 1
    fi
done
install -d -m 0755 "$ucm/$profile" "$ucm/conf.d/sm8550"
for file in AYN-Thor.conf HiFi.conf; do
    install -m 0644 "$here/ucm2/$profile/$file" "$ucm/$profile/$file"
done
for name in AYN-Thor ayn-AYNThor-; do
    dest="$ucm/conf.d/sm8550/$name.conf"
    if [[ ! -L "$dest" ]]; then ln -s "../../$profile/AYN-Thor.conf" "$dest"; fi
done
