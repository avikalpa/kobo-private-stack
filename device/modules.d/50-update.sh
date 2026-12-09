#!/bin/sh
# Check for updates when Wi-Fi comes up (rate-limited inside update.sh).
DIR=$(cd "$(dirname "$0")/.." && pwd)
case "$1" in up) exec /bin/sh "$DIR/update.sh" ;; esac
