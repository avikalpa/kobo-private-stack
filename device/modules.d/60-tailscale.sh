#!/bin/sh
# Tailscale on demand: start away from home, stay off at home, stop when the Wi-Fi goes.
DIR=$(cd "$(dirname "$0")/.." && pwd)
case "$1" in
    up)   exec /bin/sh "$DIR/tsctl.sh" auto-up ;;
    down) exec /bin/sh "$DIR/tsctl.sh" auto-down ;;
esac
