#!/bin/sh
# Forced command for a key restricted to one loopback reverse listener.
set -eu
[ "${SSH_ORIGINAL_COMMAND:-}" = kobo-reading-sync-v1 ] || exit 2
: "${XDG_RUNTIME_DIR:=/run/user/$(id -u)}"
export XDG_RUNTIME_DIR
export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
exec systemctl --user start kobo-reading-sync.service
