#!/bin/sh
# The three screens of the menu. NickelMenu gives a command under ten seconds and shows what it prints, so each
# screen answers quickly: anything slow is started in the background and the next tap shows the result.
#
#   stackctl.sh tailscale   one tap toggles Tailscale (starts it, or stops it)
#   stackctl.sh ssh         one tap toggles the SSH window (15 minutes, key login only)
#   stackctl.sh status      battery, Wi-Fi, where, Tailscale, SSH and updates at a glance
DIR=$(cd "$(dirname "$0")" && pwd)
. "$DIR/lib.sh"
KPS_TSCTL_LIB=1 KPS_TSCTL_DIR="$DIR" . "$DIR/tsctl.sh"
KPS_SSHCTL_LIB=1 KPS_SSHCTL_DIR="$DIR" . "$DIR/sshctl.sh"
WAIT="${KPS_TOGGLE_WAIT:-4}"
mkdir -p "$STATE"

bg() { nohup "$@" >/dev/null 2>&1 </dev/null & }

screen_tailscale() {
    if ts_running; then
        bg sh "$DIR/tsctl.sh" off
        echo "Tailscale: stopping."
        echo "Tap again to start it."
        return 0
    fi
    rm -f "$STATE/ts-last.txt"
    nohup sh "$DIR/tsctl.sh" on > "$STATE/ts-last.txt" 2>&1 </dev/null &
    sleep "$WAIT"
    if [ -s "$STATE/ts-last.txt" ]; then
        cat "$STATE/ts-last.txt"
    else
        echo "Tailscale: starting (up to a minute)."
        echo "Tap Stack - status to see the result."
        echo "It stops by itself when Wi-Fi goes off."
    fi
}

screen_ssh() {
    if ssh_running; then sh "$DIR/sshctl.sh" off; echo "Tap again to open it."; else sh "$DIR/sshctl.sh" on; fi
}

line_tailscale() {
    if ts_running; then
        ip4=$(timeout 3 "$TS_HOME/tailscale" --socket="$SOCK" ip -4 2>/dev/null | head -n 1)
        echo "Tailscale: ON ${ip4:-(signing in)}"
    else
        echo "Tailscale: off (automatic start: $(kps_conf TAILSCALE 0))"
        last=$(grep -a 'tailscale: ' "$LOG" 2>/dev/null | grep -a -E 'failed|refused|no |did not|cannot' | tail -n 1 | cut -c21-90)
        [ -n "$last" ] && echo "  last problem: $last"
    fi
}

screen_status() {
    b=$(kps_battery); c=""; kps_charging && c=", charging"
    echo "Battery ${b:-?}%$c"
    a=$(local_addrs | head -n 1 | awk '{print $2}')
    echo "Wi-Fi: ${a:-off}"
    at_home; case $? in 0) echo "Where: at home" ;; 1) echo "Where: away from home" ;; *) echo "Where: unknown (HOME_SUBNETS not set)" ;; esac
    line_tailscale
    ssh_line
    inst=""
    for f in "$STATE"/installed/*; do [ -f "$f" ] && inst="$inst $(basename "$f") $(cat "$f");"; done
    echo "Installed:${inst:- nothing}"
    lc=$(cat "$STATE/last-ok" 2>/dev/null); [ -n "$lc" ] && echo "Update check: $(date -d "@$lc" '+%d %b %H:%M' 2>/dev/null || echo "$lc")"
}

case "${1:-}" in
    tailscale) screen_tailscale ;;
    ssh)       screen_ssh ;;
    status)    screen_status ;;
    *)         echo "usage: stackctl.sh tailscale|ssh|status" >&2; exit 2 ;;
esac
exit 0
