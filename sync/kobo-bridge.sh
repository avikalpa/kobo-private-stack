#!/bin/sh
# Short-lived, loopback-only reader endpoint carried over an authenticated tunnel.
set -eu
: "${BRIDGE_CONFIG:=/usr/local/lib/kobo-reading-sync/bridge.conf}"
[ -f "$BRIDGE_CONFIG" ] || exit 0
get() { grep -m1 "^$1=" "$BRIDGE_CONFIG" | cut -d= -f2- | tr -d '\r'; }
primary=$(get PRIMARY_HOST); fallback=$(get FALLBACK_HOST); user=$(get SSH_USER)
port=$(get SSH_PORT); identity=$(get IDENTITY); server_port=$(get SERVER_PORT); reader_port=$(get READER_PORT)
case "$primary" in ''|*[!a-zA-Z0-9.-]*) exit 1 ;; esac
case "$fallback" in *[!a-zA-Z0-9.-]*) exit 1 ;; esac
case "$user" in ''|*[!a-zA-Z0-9_-]*) exit 1 ;; esac
case "$port:$server_port:$reader_port" in *[!0-9:]*|:*|*:) exit 1 ;; esac
case "$identity" in /usr/local/lib/kobo-reading-sync/*) ;; *) exit 1 ;; esac
[ -f "$identity" ] || exit 1
ip -4 -o addr show 2>/dev/null | grep -qE '^[0-9]+: (wlan|eth)[0-9]+ ' || exit 0
exec 9>/tmp/kobo-reading-bridge.lock
flock -n 9 || exit 0
# Kobo may leave loopback down until needed. Keep it up for other local clients.
ip link set lo up
ko=/mnt/onboard/.adds/koreader
pidfile=/tmp/kobo-reading-bridge.pid
if [ -e "$pidfile" ]; then
    previous=$(cat "$pidfile" 2>/dev/null || :)
    case "$previous" in ''|*[!0-9]*) exit 1 ;; esac
    kill -0 "$previous" 2>/dev/null && exit 1
    rm -f "$pidfile"
fi
( cd "$ko" && exec ./dropbear -F -E -s -j -k -p "127.0.0.1:$reader_port" -P "$pidfile" ) >/dev/null 2>&1 &
pid=$!
cleanup() { kill "$pid" 2>/dev/null || :; rm -f "$pidfile"; }
trap cleanup EXIT INT TERM
sleep 1
kill -0 "$pid" 2>/dev/null || exit 1
# Fallback only for a failed TCP probe; never bypass SSH authentication errors.
probe() { timeout 6 nc -w 4 "$1" "$port" </dev/null >/dev/null 2>&1; }
host=$primary
if ! probe "$host"; then [ -n "$fallback" ] && probe "$fallback" || exit 1; host=$fallback; fi
"$ko/dbclient" -T -M 600 -K 15 -o ExitOnForwardFailure=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -i "$identity" -p "$port" -R "127.0.0.1:$server_port:127.0.0.1:$reader_port" "$user@$host" kobo-reading-sync-v1
