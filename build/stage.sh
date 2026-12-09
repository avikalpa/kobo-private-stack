#!/bin/bash
# Put the stack on a Kobo that is mounted over USB.
#
#   build/stage.sh /path/to/mounted/KOBOeReader [--source https://.../manifest.txt] [--pubkey FILE] [--sideloaded]
#
# - copies device/ to .adds/kobo-private-stack/ (never overwrites update.conf)
# - stages the udev rule as .kobo/KoboRoot.tgz, unless a KoboRoot.tgz is already
#   waiting (a pending firmware or NickelMenu install is never replaced)
# - writes the NickelMenu entries; KOReader then starts through the launcher
# Then eject: the Kobo installs the rule and restarts.
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
K=${1:?mount point of the Kobo}; shift || true
SRC=""; SIDELOAD=0; PUB="$HERE/channel/pubkey.pem"
while [ $# -gt 0 ]; do
    case "$1" in
        --source) SRC=$2; shift 2 ;;
        --sideloaded) SIDELOAD=1; shift ;;
        --pubkey) PUB=$2; shift 2 ;;
        *) echo "unknown option $1" >&2; exit 2 ;;
    esac
done
[ -f "$K/.kobo/version" ] || { echo "$K does not look like a Kobo (no .kobo/version)" >&2; exit 1; }
. "$HERE/device/names.sh"

H="$K/.adds/kobo-private-stack"
mkdir -p "$H" "$K/.adds/nm"
cp -r "$HERE/device/." "$H/"
[ -f "$PUB" ] || { echo "no public key at $PUB (build/keygen.sh makes one; --pubkey FILE)" >&2; exit 1; }
cp "$PUB" "$H/pubkey.pem"
# a known-good signed manifest, so the device can prove its OpenSSL accepts it and rejects a changed copy
SELF="$(dirname "$PUB")"
if [ -f "$SELF/manifest.txt" ] && [ -f "$SELF/manifest.txt.sig" ]; then
    mkdir -p "$H/selftest"; cp "$SELF/manifest.txt" "$SELF/manifest.txt.sig" "$H/selftest/"
fi
if [ ! -f "$H/update.conf" ]; then
    printf 'SOURCE=%s\nCHECK_HOURS=24\nMIN_BATTERY=40\n' "$SRC" > "$H/update.conf"
elif [ -n "$SRC" ]; then
    echo "update.conf exists, left as it is (edit SOURCE there to change it)"
fi

# Kobo firmware 4.17 and later indexes hidden folders, and KOReader lives in one: without this
# setting every KOReader file shows up as a "book" after a reboot. The config is backed up first
# and only a missing line is added.
CONF="$K/.kobo/Kobo/Kobo eReader.conf"
EXCL='ExcludeSyncFolders=(\\.(?!kobo|adobe).+|([^.][^/]*/)+\\..+)'
if [ -f "$CONF" ]; then
    mkdir -p "$H/backup"
    if ! grep -q '^ExcludeSyncFolders=' "$CONF"; then
        cp "$CONF" "$H/backup/Kobo-eReader.conf.$(date +%Y%m%d-%H%M%S)"
        if grep -q '^\[FeatureSettings\]' "$CONF"; then
            EXCL="$EXCL" awk '{print} /^\[FeatureSettings\]/ && !done {print ENVIRON["EXCL"]; done=1}' "$CONF" > "$CONF.new" && mv "$CONF.new" "$CONF"
        else
            printf '\n[FeatureSettings]\n%s\n' "$EXCL" >> "$CONF"
        fi
        echo "added ExcludeSyncFolders (hidden folders are no longer indexed as books)"
    fi
    if [ "$SIDELOAD" = 1 ] && ! grep -q '^SideloadedMode=' "$CONF"; then
        cp "$CONF" "$H/backup/Kobo-eReader.conf.sideload.$(date +%Y%m%d-%H%M%S)"
        awk '{print} /^\[ApplicationPreferences\]/ && !done {print "SideloadedMode=true"; done=1}' "$CONF" > "$CONF.new" && mv "$CONF.new" "$CONF"
        echo "enabled sideloaded mode (setup no longer asks for an account)"
    fi
else
    echo "no Kobo config yet (the device has not finished its first start): run this again afterwards"
fi

# the rule, as a KoboRoot.tgz
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/etc/udev/rules.d"
cp "$HERE/udev/$KPS_RULE_NAME" "$T/etc/udev/rules.d/$KPS_RULE_NAME"
chmod 644 "$T/etc/udev/rules.d/$KPS_RULE_NAME"
if [ -e "$K/.kobo/KoboRoot.tgz" ]; then
    echo "a KoboRoot.tgz is already waiting on the device: not replaced; run this again after it installs"
else
    # only the one file: directory entries would reset the modes of /etc and /etc/udev
    tar --owner=0 --group=0 --numeric-owner -C "$T" -czf "$K/.kobo/KoboRoot.tgz" "etc/udev/rules.d/$KPS_RULE_NAME"
    echo "staged the udev rule as .kobo/KoboRoot.tgz"
fi

# NickelMenu fields are split on ":", so a label must never contain one (a colon in a label
# makes the whole file a "Config Error" and offers to uninstall NickelMenu).
cat > "$K/.adds/nm/kobo-private-stack" <<'NM'
menu_item :main :KOReader :cmd_spawn :quiet:/bin/sh /mnt/onboard/.adds/kobo-private-stack/launch-koreader.sh
menu_item :main :Stack - check for updates :cmd_spawn :quiet:/bin/sh /mnt/onboard/.adds/kobo-private-stack/update.sh --force
menu_item :main :Stack - preflight report :cmd_spawn :quiet:/bin/sh /mnt/onboard/.adds/kobo-private-stack/preflight.sh
menu_item :main :Stack - Tailscale on :cmd_spawn :quiet:/bin/sh /mnt/onboard/.adds/kobo-private-stack/tsctl.sh on
menu_item :main :Stack - Tailscale off :cmd_spawn :quiet:/bin/sh /mnt/onboard/.adds/kobo-private-stack/tsctl.sh off
menu_item :main :Stack - Tailscale status :cmd_output :20000:/bin/sh /mnt/onboard/.adds/kobo-private-stack/tsctl.sh status
menu_item :main :Stack - status :cmd_output :20000:cat /mnt/onboard/.adds/kobo-private-stack/state/status.txt
NM
# the older direct KOReader entry would show twice
rm -f "$K/.adds/nm/koreader"
sync
echo "done; eject and unplug the Kobo"
