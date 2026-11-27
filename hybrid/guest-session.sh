#!/bin/bash
set -u
uid=$(id -u xnu) || exit 1
gui() { launchctl asuser "$uid" sudo -H -u xnu "$@"; }
router='/Users/xnu/Applications/Thor Dual Input.app/Contents/MacOS/ThorDualInput'
layout_hash=${1:?}
touch_hash=${2:?}
firefox_hash=${3:?}
[[ $layout_hash =~ ^[0-9a-f]{64}$ && $touch_hash =~ ^[0-9a-f]{64}$ &&
   $firefox_hash =~ ^[0-9a-f]{64}$ ]] || exit 1
firefox=/Applications/Firefox.app
transfer=http://192.168.77.1:18489
fetch() {
    curl -fsS --max-time "${4:-15}" "$transfer/$1" -o "$3" &&
        printf '%s  %s\n' "$2" "$3" | shasum -a 256 -c
}

tile() {
    local url="file://${2// /%20}/"
    # The Dock expects a numeric URL type. OpenStep dictionaries passed to
    # defaults turn that value into a string and display a question mark.
    printf '<dict><key>tile-type</key><string>file-tile</string><key>tile-data</key><dict><key>file-label</key><string>%s</string><key>file-data</key><dict><key>_CFURLString</key><string>%s</string><key>_CFURLStringType</key><integer>15</integer></dict></dict></dict>' "$1" "$url"
}

set_dock() (
    local apps=/Users/xnu/Applications stage= safari restart_dock=false
    local settings='/System/Applications/System Settings.app'
    local marker=/Users/xnu/Library/Preferences/.thor-hybrid-dock-v2
    local -a browsers
    trap '
        if [[ -n $stage ]]; then gui rm -rf -- "$stage"; fi
        if $restart_dock; then gui pkill -x Dock || true; fi
    ' EXIT
    # The upper display is primary and has the leftmost edge in this layout.
    # A side Dock also avoids the shared bottom edge above the lower panel.
    if [[ $(gui defaults read com.apple.spaces spans-displays 2>/dev/null) != 1 ]]; then
        gui defaults write com.apple.spaces spans-displays -bool true || exit 1
        restart_dock=true
    fi
    if [[ $(gui defaults read com.apple.dock orientation 2>/dev/null) != left ]]; then
        gui defaults write com.apple.dock orientation -string left || exit 1
        restart_dock=true
    fi
    if [[ -x $firefox/Contents/MacOS/firefox ]]; then
        marker=/Users/xnu/Library/Preferences/.thor-hybrid-dock-v3
    fi
    [[ ! -f $marker ]] || exit 0
    safari=$(cd -P /Applications/Safari.app && pwd -P) || exit 1
    [[ -f $safari/Contents/Info.plist && -f $settings/Contents/Info.plist ]] || exit 1
    local lab="$apps/Thor Touch Lab Common.app"
    if [[ ! -e $lab ]]; then
        stage=$(gui mktemp -d "$apps/.thor-touch-lab.XXXXXXXX") &&
            fetch "thor-touch-lab-${touch_hash:0:16}.zip" "$touch_hash" "$stage/app.zip" &&
            chmod 0644 "$stage/app.zip" &&
            gui ditto -x -k "$stage/app.zip" "$stage" &&
            gui codesign --verify --deep --strict "$stage/Thor Touch Lab Common.app" &&
            gui mv "$stage/Thor Touch Lab Common.app" "$lab" || exit 1
    fi
    [[ -x $lab/Contents/MacOS/ThorTouchLab ]] || exit 1
    browsers=("$(tile 'Safari' "$safari")")
    if [[ -x $firefox/Contents/MacOS/firefox ]]; then
        browsers+=("$(tile 'Firefox' "$firefox")")
    fi
    gui defaults write com.apple.dock persistent-apps -array \
        "${browsers[@]}" \
        "$(tile 'Thor Touch Lab' "$lab")" \
        "$(tile 'System Settings' "$settings")" &&
        gui defaults write com.apple.dock persistent-others -array &&
        gui defaults write com.apple.dock show-recents -bool false &&
        gui touch "$marker" || exit 1
    restart_dock=true
    echo THOR_HOST_DOCK_CONFIGURED
)

install_firefox() (
    [[ ! -e $firefox ]] || exit 0
    local lock=/private/tmp/thor-firefox-install.lock stage=
    mkdir "$lock" 2>/dev/null || exit 0
    trap '[[ -z $stage ]] || rm -rf -- "$stage"; rmdir "$lock"' EXIT
    stage=$(mktemp -d /Applications/.thor-firefox.XXXXXXXX) &&
        fetch "thor-firefox-${firefox_hash:0:16}.zip" "$firefox_hash" "$stage/firefox.zip" 300 &&
        ditto -x -k "$stage/firefox.zip" "$stage" &&
        codesign --verify --deep --strict \
            -R='identifier "org.mozilla.firefox" and anchor apple generic and certificate leaf[subject.OU] = "43AQ936H96"' \
            "$stage/Firefox.app" &&
        mv -n "$stage/Firefox.app" "$firefox" &&
        [[ -x $firefox/Contents/MacOS/firefox ]] || exit 1
    echo THOR_HOST_FIREFOX_INSTALLED
)

layout=$(mktemp /private/tmp/thor-display-layout.XXXXXXXX) || exit 1
trap 'rm -f "$layout"' EXIT
if ! fetch "thor-display-layout-${layout_hash:0:16}" "$layout_hash" "$layout" || ! chmod 755 "$layout"; then
    echo THOR_HOST_ARRANGEMENT_PENDING
    exit 1
fi
for attempt in $(seq 1 80); do
    if pgrep -x Finder >/dev/null && pgrep -x Dock >/dev/null &&
        gui "$layout" && gui "$router" --arrange; then
        echo THOR_HOST_RESTORED_ARRANGEMENT
        set_dock || echo THOR_HOST_DOCK_PENDING
        label=org.xnulinux.ThorDualInput
        if ! launchctl print "gui/$uid/$label" 2>/dev/null | grep -Eq 'state = running'; then
            if launchctl print "gui/$uid/$label" >/dev/null 2>&1; then
                launchctl kickstart -k "gui/$uid/$label" || true
            else
                gui launchctl submit -l "$label" -o "/private/tmp/thor-dual-pointer-$uid.log" -e "/private/tmp/thor-dual-pointer-$uid.log" -- "$router" --run || true
            fi
        fi
        sleep 2
        if launchctl print "gui/$uid/$label" 2>/dev/null | grep -Eq 'state = running'; then
            echo THOR_HOST_RESTORED_TAGGED_POINTER
        else
            echo THOR_HOST_RESTORED_LEGACY_POINTER
        fi
        if [[ ! -e $firefox ]]; then
            ( install_firefox && set_dock || echo THOR_HOST_FIREFOX_PENDING ) </dev/null &
        fi
        exit
    fi
    sleep 2
done
echo THOR_HOST_ARRANGEMENT_PENDING
exit 1
