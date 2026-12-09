#!/bin/sh
# Run by udev when the Wi-Fi interface appears. It must return at once (udev
# waits), so it puts itself in the background, waits for an address, lets the
# clock settle, then runs the modules in order. Updates are one module.
DIR=$(cd "$(dirname "$0")" && pwd)
. "$DIR/lib.sh"

if [ "$1" != "--run" ]; then
    /bin/sh "$0" --run >/dev/null 2>&1 &
    exit 0
fi

# wait up to 90 s for an IPv4 address on the interface
i=0
while [ $i -lt 45 ]; do
    ip -4 addr show 2>/dev/null | grep -q 'inet .* wlan' && break
    ifconfig wlan0 2>/dev/null | grep -q 'inet addr' && break
    sleep 2; i=$((i + 1))
done
[ $i -ge 45 ] && { kps_log "wifi-up: no address, giving up"; exit 0; }
sleep 10    # a freshly started Kobo has a wrong clock until it syncs

for m in "$DIR"/modules.d/*.sh; do
    [ -f "$m" ] || continue
    /bin/sh "$m" up || kps_log "module $(basename "$m") failed"
done
