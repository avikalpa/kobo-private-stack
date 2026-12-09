#!/bin/sh
# Run by udev when the Wi-Fi interface goes away: tell each module, last first. Nothing may stay
# running without a network, so this is what keeps the battery cost at zero while Wi-Fi is off.
DIR=$(cd "$(dirname "$0")" && pwd)
. "$DIR/lib.sh"
list=""
for m in "$DIR"/modules.d/*.sh; do [ -f "$m" ] && list="$m $list"; done     # reversed
for m in $list; do
    /bin/sh "$m" down || kps_log "module $(basename "$m") down failed"
done
exit 0
