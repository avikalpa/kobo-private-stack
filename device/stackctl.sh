#!/bin/sh
# The screens of the menu. Each entry is a switch: one tap changes it, and the screen says, in this order,
#   1. the new state, as a headline        ("SSH is ON")
#   2. what to do with it                  (the command to connect, the address, what was updated)
#   3. what the next tap will do           ("Tap SSH again to turn it off.")
#   4. one line on everything else         (the other switch, battery, Wi-Fi, home or away)
#
#   stackctl.sh ssh         SSH on/off (key login only; closes itself after SSH_MINUTES or when Wi-Fi goes)
#   stackctl.sh tailscale   Tailscale on/off; a tap while it is starting shows progress instead of cancelling
#   stackctl.sh updates     check for updates; a tap while a check runs shows its progress
#   stackctl.sh status      the state lines alone (what you read over SSH)
#
# NickelMenu shows what this prints (cmd_output, under ten seconds), so slow work runs detached and the
# screen reports what it can see within a few seconds. The text is also kept in state/screen.txt.
DIR=$(cd "$(dirname "$0")" && pwd)
. "$DIR/lib.sh"
KPS_TSCTL_LIB=1 KPS_TSCTL_DIR="$DIR" . "$DIR/tsctl.sh"
KPS_SSHCTL_LIB=1 KPS_SSHCTL_DIR="$DIR" . "$DIR/sshctl.sh"
WAIT="${KPS_TOGGLE_WAIT:-5}"
SCREEN="$STATE/screen.txt"
mkdir -p "$STATE"

ts_addr() { timeout 3 "$TS_HOME/tailscale" --socket="$SOCK" ip -4 2>/dev/null | head -n 1; }
wifi_addr() { local_addrs | head -n 1 | awk '{print $2}'; }
age() { s=$(cat "$1" 2>/dev/null); case "$s" in ""|*[!0-9]*) echo 0 ;; *) echo $(( $(kps_now) - s )) ;; esac; }

# The last Tailscale problem in words a reader can act on.
ts_problem() {
    last=$(grep -a 'tailscale: ' "$LOG" 2>/dev/null | tail -n 3 | grep -a -E 'failed|refused|did not|cannot|skipped' | tail -n 1 | cut -c21-)
    [ -n "$last" ] || return 0
    case "$last" in
        *"no space left"*)            echo "Last try failed: no room to save its state." ;;
        *[Aa]uth*key*|*"invalid key"*|*expired*) echo "Last try failed: the sign-in key was refused or has expired." ;;
        *"no Wi-Fi"*|*network*|*timeout*|*"timed out"*) echo "Last try failed: could not reach the internet." ;;
        *battery*)                    echo "Last try refused: battery too low (charge it, or 50% and up)." ;;
        *)                            echo "Last try: $(echo "$last" | cut -c1-70)" ;;
    esac
}

# One line about everything, for the bottom of every screen.
summary() {
    b=$(kps_battery); c=""; kps_charging && c=" charging"
    a=$(wifi_addr)
    if [ -z "$a" ]; then w="Wi-Fi off"
    else at_home; case $? in 0) w="Wi-Fi on, at home" ;; 1) w="Wi-Fi on, away" ;; *) w="Wi-Fi on" ;; esac; fi
    if ssh_running; then s="SSH on"; else s="SSH off"; fi
    if ts_running; then [ -e "$STATE/ts-starting" ] && t="Tailscale starting" || t="Tailscale on"; else t="Tailscale off"; fi
    echo "$s · $t"
    echo "Battery ${b:-?}%$c · $w"
}

show() { { cat; echo; echo "-----"; summary; } > "$SCREEN.new"; mv "$SCREEN.new" "$SCREEN"; cat "$SCREEN"; }

ssh_screen() {
    if ssh_running; then
        until=$(cat "$SSH_UNTIL" 2>/dev/null); case "$until" in ""|*[!0-9]*) until=0 ;; esac
        echo "SSH is ON"
        echo
        echo "Connect from your computer:"
        echo "  ssh -p $SSH_PORT root@$(wifi_addr)"
        tip=""; ts_running && tip=$(ts_addr)
        [ -n "$tip" ] && echo "  or over Tailscale: ssh -p $SSH_PORT root@$tip"
        if [ "$until" -eq 0 ]; then echo "Stays on until you turn it off or Wi-Fi goes off."
        else left=$(( (until - $(kps_now) + 59) / 60 )); [ $left -lt 0 ] && left=0
             echo "Turns itself off in $((left / 60)) h $((left % 60)) min, or when Wi-Fi goes off."; fi
        echo
        echo "Tap SSH again to turn it off."
    else
        echo "SSH is OFF"
        [ -n "$1" ] && { echo; echo "$1"; }
        echo
        echo "Tap SSH to turn it on."
    fi
}

toggle_ssh() {
    if ssh_running; then
        sh "$DIR/sshctl.sh" off >/dev/null 2>&1
        ssh_screen | show
    else
        why=$(sh "$DIR/sshctl.sh" on 2>&1 | grep -v '^SSH: ON' | head -n 2 | sed 's/^SSH: //')
        case "$why" in
            *"no Wi-Fi"*) why="It needs Wi-Fi. Turn Wi-Fi on, then tap SSH again." ;;
            *"no authorized key"*) why="No computer key is installed, so it will not start (a password login is never offered)." ;;
        esac
        ssh_screen "$why" | show
    fi
}

ts_screen() {
    if ts_running && [ -e "$STATE/ts-starting" ]; then
        echo "Tailscale is STARTING ($(age "$STATE/ts-starting") s)"
        echo
        echo "Signing in usually takes under a minute; it gives up by itself after 90 s."
        echo
        echo "Tap Tailscale again to see how it went."
    elif ts_running; then
        ip=$(ts_addr)
        echo "Tailscale is ON"
        echo
        echo "Address: ${ip:-(none yet)}"
        echo "The library is reachable from anywhere."
        echo
        echo "Tap Tailscale again to turn it off."
    else
        echo "Tailscale is OFF"
        [ -n "$1" ] && { echo; echo "$1"; }
        p=$(ts_problem); [ -n "$p" ] && [ -z "$1" ] && { echo; echo "$p"; }
        echo
        echo "Tap Tailscale to turn it on."
    fi
}

toggle_tailscale() {
    if ts_running && [ -e "$STATE/ts-starting" ] && [ "$(age "$STATE/ts-starting")" -lt 150 ]; then
        ts_screen | show                                  # starting: a tap shows progress, never a second start
    elif ts_running; then
        sh "$DIR/tsctl.sh" off >/dev/null 2>&1 &
        i=0; while [ $i -lt "$WAIT" ] && ts_running; do sleep 1; i=$((i + 1)); done
        ts_screen | show
    else
        rm -f "$STATE/ts-last.txt"
        nohup sh "$DIR/tsctl.sh" on > "$STATE/ts-last.txt" 2>&1 </dev/null &
        i=0; while [ $i -lt "$WAIT" ]; do
            sleep 1; i=$((i + 1))
            grep -q -E '^(up|refusing|failed)' "$STATE/ts-last.txt" 2>/dev/null && break
        done
        msg=""
        case "$(head -n 1 "$STATE/ts-last.txt" 2>/dev/null)" in
            refusing*) msg="Not started: the battery is low. Charge the Kobo, or wait until it has 50% or more." ;;
            failed*)   msg=$(ts_problem) ;;
        esac
        ts_screen "$msg" | show
    fi
}

updates_screen() {
    if [ -e "$STATE/upd-running" ] && [ "$(age "$STATE/upd-running")" -lt 600 ]; then
        echo "Checking for updates ($(age "$STATE/upd-running") s)"
        echo
        tail -n 3 "$STATE/upd-new.txt" 2>/dev/null | sed 's/^/  /'
        echo
        echo "Tap Updates again to see the result."
        return
    fi
    f="$STATE/upd-new.txt"
    if grep -a -q 'installed' "$f"; then echo "Updated"
    elif grep -a -q 'downloaded and verified\|waiting' "$f"; then echo "Update ready"
    elif grep -a -q 'refused\|failed\|mismatch\|skipped\|deferred' "$f"; then echo "Could not finish the check"
    else echo "Up to date"; fi
    echo
    while IFS= read -r l; do
        case "$l" in
            *"installed "*)          echo "  ${l%%:*} ${l##*installed } installed" ;;
            *"downloaded and verified"*) : ;;
            *"waiting, KOReader is open"*) echo "  ${l%%:*}: installs when you close KOReader" ;;
            *"battery low"*)         echo "  Battery too low; charge it, or wait for 40%." ;;
            *"manifest fetch failed"*) echo "  The update server could not be reached." ;;
            *"manifest refused"*)    echo "  The update list was refused (${l#*refused: })." ;;
            *"deferred"*)            echo "  ${l%%:*}: a large download, done at home." ;;
            *"download failed"*|*"checksum"*|*"wrong size"*) echo "  ${l%%:*}: download failed, tries again later." ;;
            *)                       echo "  $l" ;;
        esac
    done < "$f"
    echo
    echo "Installed:"
    found=0
    for i in "$STATE"/installed/*; do [ -f "$i" ] && { echo "  $(basename "$i") $(cat "$i")"; found=1; }; done
    [ "$found" = 1 ] || echo "  nothing yet"
    echo
    echo "Updates also run by themselves when Wi-Fi comes on."
}

run_updates() {
    before=$(wc -l < "$LOG" 2>/dev/null || echo 0)
    sh "$DIR/update.sh" --force >/dev/null 2>&1
    tail -n +"$((before + 1))" "$LOG" 2>/dev/null | cut -c21- \
        | grep -a -v 'signature verified\|check finished\|not due' > "$STATE/upd-new.tmp"
    mv "$STATE/upd-new.tmp" "$STATE/upd-new.txt"
    rm -f "$STATE/upd-running"
}

toggle_updates() {
    if [ -e "$STATE/upd-running" ] && [ "$(age "$STATE/upd-running")" -lt 600 ]; then updates_screen | show; return; fi
    kps_now > "$STATE/upd-running"; : > "$STATE/upd-new.txt"
    if [ -n "${KPS_UPDATES_FOREGROUND:-}" ]; then run_updates
    else
        nohup sh "$0" _run-updates >/dev/null 2>&1 </dev/null &
        i=0; while [ $i -lt "$WAIT" ] && [ -e "$STATE/upd-running" ]; do sleep 1; i=$((i + 1)); done
    fi
    updates_screen | show
}

case "${1:-}" in
    ssh)          toggle_ssh ;;
    tailscale)    toggle_tailscale ;;
    updates)      toggle_updates ;;
    _run-updates) run_updates ;;
    status)       { ssh_screen | head -n 1; ts_screen | head -n 1; } | show ;;
    *)            echo "usage: stackctl.sh ssh|tailscale|updates|status" >&2; exit 2 ;;
esac
exit 0
