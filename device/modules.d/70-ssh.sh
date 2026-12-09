#!/bin/sh
# The SSH window never opens by itself; this only makes sure it closes when the Wi-Fi goes away.
DIR=$(cd "$(dirname "$0")/.." && pwd)
case "$1" in down) exec /bin/sh "$DIR/sshctl.sh" off ;; esac
