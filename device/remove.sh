#!/bin/sh
# Take the stack off the Kobo: the udev rule and the folder. Run from NickelMenu
# ("Remove stack") or over SSH. It does not touch KOReader, its settings, or any
# plugin the updater installed (those are ordinary KOReader files).
DIR=$(cd "$(dirname "$0")" && pwd)
. "$DIR/names.sh"
rm -f "${KPS_ROOT:-}$KPS_RULE_PATH"
rm -f "${KPS_ONBOARD:-/mnt/onboard}/.adds/nm/kobo-private-stack"
rm -rf "$DIR"
