#!/bin/sh
# Bridge the already-running reader; the plugin handles subsequent launches.
exec 9>/tmp/kobo-reading-supervisor.lock
flock -n 9 || exit 0
while ps w | grep -q '[r]eader[.]lua'; do
    /bin/sh /mnt/onboard/.adds/kobo-reading-sync/bridge.sh || :
    sleep 120
done
