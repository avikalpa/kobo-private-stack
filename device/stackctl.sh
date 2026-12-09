#!/bin/sh
# The two switches of the menu. Each toggles one thing, then shows the state of both below it.
#
#   stackctl.sh ssh         toggle the SSH window (key login only; stays open for a long session, see SSH_MINUTES)
#   stackctl.sh tailscale   toggle Tailscale (starts it, or stops it)
#   stackctl.sh updates     check for updates now; shows what was found, what was installed, and what is installed
#   stackctl.sh status      the state block alone (also what you reach over SSH)
#
# The menu starts a toggle with cmd_spawn, which detaches it for good (NickelMenu's own examples start servers
# that way), and then shows state/screen.txt with a chained cmd_output; a command that NickelMenu waits for is
# not trusted to leave a server running. The text is also printed, for use over SSH.
DIR=$(cd "$(dirname "$0")" && pwd)
. "$DIR/lib.sh"
KPS_TSCTL_LIB=1 KPS_TSCTL_DIR="$DIR" . "$DIR/tsctl.sh"
KPS_SSHCTL_LIB=1 KPS_SSHCTL_DIR="$DIR" . "$DIR/sshctl.sh"
WAIT="${KPS_TOGGLE_WAIT:-4}"
SCREEN="$STATE/screen.txt"
mkdir -p "$STATE"

line_tailscale() {
    if ts_running; then
        ip4=$(timeout 3 "$TS_HOME/tailscale" --socket="$SOCK" ip -4 2>/dev/null | head -n 1)
        if [ -e "$STATE/ts-starting" ]; then echo "Tailscale: STARTING (signing in...)"; else echo "Tailscale: ON ${ip4:-(no address yet)}"; fi
    else
        echo "Tailscale: off (automatic start: $(kps_conf TAILSCALE 0))"
        last=$(grep -a 'tailscale: ' "$LOG" 2>/dev/null | grep -a -E 'failed|refused|no |did not|cannot|skipped' | tail -n 1 | cut -c21-84)
        [ -n "$last" ] && echo "  last problem: $last"
    fi
}

state_block() {
    b=$(kps_battery); c=""; kps_charging && c=", charging"
    a=$(local_addrs | head -n 1 | awk '{print $2}')
    echo "Battery ${b:-?}%$c   Wi-Fi ${a:-OFF}"
    at_home; case $? in 0) echo "Where: at home" ;; 1) echo "Where: away from home" ;; *) echo "Where: unknown (HOME_SUBNETS not set)" ;; esac
    ssh_line
    line_tailscale
}

# say(): the first lines are what just happened; then the state of both switches
finish() { { cat "$1" 2>/dev/null; echo "---"; state_block; } > "$SCREEN.new"; mv "$SCREEN.new" "$SCREEN"; cat "$SCREEN"; }

toggle_ssh() {
    echo "SSH: working..." > "$SCREEN"
    if ssh_running; then sh "$DIR/sshctl.sh" off > "$STATE/last.txt"; else sh "$DIR/sshctl.sh" on > "$STATE/last.txt" 2>&1; fi
    finish "$STATE/last.txt"
}

toggle_tailscale() {
    echo "Tailscale: working..." > "$SCREEN"
    if ts_running; then
        sh "$DIR/tsctl.sh" off > "$STATE/last.txt" 2>&1 &
        sleep "$WAIT"
        echo "Tailscale: stopped. Tap again to start." > "$STATE/last.txt"
    else
        rm -f "$STATE/ts-last.txt"
        nohup sh "$DIR/tsctl.sh" on > "$STATE/ts-last.txt" 2>&1 </dev/null &
        sleep "$WAIT"
        if [ -s "$STATE/ts-last.txt" ]; then cp "$STATE/ts-last.txt" "$STATE/last.txt"
        else echo "Tailscale: starting (up to a minute). Tap again to cancel; tap SSH or Tailscale later to see the result." > "$STATE/last.txt"; fi
    fi
    finish "$STATE/last.txt"
}

# What the check did, in plain words, then what is installed and when it last ran.
toggle_updates() {
    echo "Updates: checking... (tap Updates again in a minute to see the result)" > "$SCREEN"
    before=$(wc -l < "$LOG" 2>/dev/null || echo 0)
    sh "$DIR/update.sh" --force >/dev/null 2>&1
    tail -n +"$((before + 1))" "$LOG" 2>/dev/null | cut -c21- | grep -a -v 'signature verified\|check finished' > "$STATE/new-log.txt"
    {
        if grep -a -q 'installed\|downloaded and verified' "$STATE/new-log.txt"; then echo "Updates: something changed"
        elif grep -a -q 'refused\|failed\|mismatch\|skipped\|waiting\|deferred' "$STATE/new-log.txt"; then echo "Updates: not finished"
        else echo "Updates: nothing new, you are up to date"; fi
        cat "$STATE/new-log.txt"
    } > "$STATE/last.txt"
    { cat "$STATE/last.txt"; echo "---"; echo "Installed:"
      found=0
      for f in "$STATE"/installed/*; do [ -f "$f" ] && { echo "  $(basename "$f") $(cat "$f")"; found=1; }; done
      [ "$found" = 1 ] || echo "  nothing yet"
      for p in "$STATE"/pending/*; do [ -d "$p" ] && echo "  waiting to install: $(basename "$p") $(cat "$p/version" 2>/dev/null)"; done
      state_block | head -n 1
    } > "$SCREEN.new"; mv "$SCREEN.new" "$SCREEN"; cat "$SCREEN"
}

case "${1:-}" in
    updates)   toggle_updates ;;
    ssh)       toggle_ssh ;;
    tailscale) toggle_tailscale ;;
    status)    : > "$STATE/last.txt"; finish "$STATE/last.txt" ;;
    *)         echo "usage: stackctl.sh ssh|tailscale|updates|status" >&2; exit 2 ;;
esac
exit 0
