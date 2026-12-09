#!/bin/sh
# Tailscale on demand. Kernel tunnel only (Ink Away refuses to run behind a proxy, so Tailscale's
# userspace mode is unusable here). The daemon is not resident: it runs only while the Wi-Fi is up
# AND the Kobo is away from the home network, and it stops when the Wi-Fi goes away.
#
#   tsctl.sh auto-up      what the Wi-Fi hook runs (needs TAILSCALE=1 in update.conf)
#   tsctl.sh auto-down    what the Wi-Fi hook runs when the interface goes away
#   tsctl.sh on [--force] start by hand (needs charging or MIN_BATTERY_MANUAL % battery (50), unless --force; at home it does not accept routes)
#   tsctl.sh off          stop and remove the hosts entry
#   tsctl.sh status       write and print a short status
#   tsctl.sh reset        clear the "start did not finish" guard
#
# update.conf keys (this file is private to the owner; none of it belongs in a repository):
#   TAILSCALE=1               opt in to automatic start (default 0)
#   HOME_SUBNETS=192.168.0.0/22   if a non-Tailscale interface has an address in one of these, the Kobo
#                                 is at home: stay stopped. Unset = do nothing at all (safe for battery).
#   LIBRARY_HOST / LIBRARY_IP the names served by the home proxy (space separated, e.g. a library and a
#                             read-it-later service) and its address, written to /etc/hosts while up
#   TS_HOSTNAME               name of this device in the tailnet (default kobo)
#   CA_BUNDLE                 certificate bundle the daemon trusts (default: KOReader's data/ca-bundle.crt)
#   MIN_BATTERY_TS            battery % below which automatic start is skipped when not charging (30)
DIR=${KPS_TSCTL_DIR:-$(cd "$(dirname "$0")" && pwd)}
. "$DIR/lib.sh"

TS_HOME="$KPS_HOME/ts"
TS_STATE="${KPS_TS_STATE:-}"                       # chosen by pick_state_dir unless a test fixes it; never the USB-readable partition
TS_RUN="${KPS_TS_RUN:-/var/run/tailscale}"
HOSTS="${KPS_HOSTS:-/etc/hosts}"
TS_LOG="${KPS_TS_LOG:-/tmp/tailscaled.log}"        # tmpfs: no flash wear, not visible over USB
HB="# kobo-private-stack begin"; HE="# kobo-private-stack end"
# The Kobo has no system certificate store and this program carries no root certificates of its own,
# so without a bundle it cannot verify the login server and never registers. KOReader ships one.
CA_BUNDLE="${KPS_CA_BUNDLE:-$(kps_conf CA_BUNDLE "$KPS_ONBOARD/.adds/koreader/data/ca-bundle.crt")}"   # update.conf CA_BUNDLE= overrides
SOCK="$TS_RUN/tailscaled.sock"; PIDF="$TS_RUN/tailscaled.pid"


# Where the node's private state lives. It must be OFF the USB-readable partition, must survive a reboot
# (so not memory-backed), and must really accept writes: the first device had a /var/lib that took a few
# bytes and then refused the state file ("no space left on device") although / had hundreds of MB free.
# Candidates are tried with a real 2 MB write. A folder that already holds a node's state wins, but only if it is
# itself a lasting place: on the first device /var/lib is a 16 KB memory-backed filesystem that a failed start had
# already left a stub state file in.
TS_CANDIDATES="${KPS_TS_CANDIDATES:-$(kps_conf TS_STATE "") /usr/local/lib/tailscale /etc/tailscale /var/lib/tailscale}"
fs_of() { _mp=$(df -P "$1" 2>/dev/null | tail -n 1 | awk '{print $6}'); awk -v p="$_mp" '$2==p{t=$3} END{print t}' /proc/mounts 2>/dev/null; }
pick_state_dir() {
    for d in $TS_CANDIDATES; do
        if [ -f "$d/tailscaled.state" ]; then
            case "$(fs_of "$d")" in tmpfs|ramfs) ;; *) echo "$d"; return 0 ;; esac
        fi
    done
    for d in $TS_CANDIDATES; do
        mkdir -p "$d" 2>/dev/null || { kps_log "tailscale: state folder $d: cannot create"; continue; }
        case "$(fs_of "$d")" in tmpfs|ramfs) kps_log "tailscale: state folder $d: memory-backed, skipped"; continue ;; esac
        if dd if=/dev/zero of="$d/.probe" bs=1024 count=2048 2>/dev/null && sync && rm -f "$d/.probe"; then
            echo "$d"; return 0
        fi
        rm -f "$d/.probe"; kps_log "tailscale: state folder $d: a 2 MB write failed, skipped"
    done
    return 1
}

# BusyBox ash treats `kill -0 ""` as "signal my own process group" and succeeds, so only a number is ever signalled
ts_pid() { _tp=$(cat "$PIDF" 2>/dev/null); case "$_tp" in ""|*[!0-9]*) return 1 ;; esac; echo "$_tp"; }
ts_running() { _tr=$(ts_pid) && kill -0 "$_tr" 2>/dev/null; }

hosts_remove() {
    [ -f "$HOSTS" ] || return 0
    awk -v b="$HB" -v e="$HE" '$0==b{skip=1; next} $0==e{skip=0; next} !skip' "$HOSTS" > "$HOSTS.kps" && cat "$HOSTS.kps" > "$HOSTS"; rm -f "$HOSTS.kps"
}
hosts_add() {
    h=$(kps_conf LIBRARY_HOST ""); a=$(kps_conf LIBRARY_IP "")
    [ -n "$h" ] && [ -n "$a" ] || return 0
    hosts_remove
    printf '%s\n%s %s\n%s\n' "$HB" "$a" "$h" "$HE" >> "$HOSTS"
}

stop_ts() {
    if ts_running; then
        p=$(ts_pid); kill "$p" 2>/dev/null
        i=0; while [ $i -lt 10 ] && kill -0 "$p" 2>/dev/null; do sleep 1; i=$((i + 1)); done
        kill -0 "$p" 2>/dev/null && kill -9 "$p" 2>/dev/null
    fi
    rm -f "$PIDF" "$SOCK"
    hosts_remove
    $IPC link del tailscale0 >/dev/null 2>&1
    kps_log "tailscale: stopped"
}

# start_ts ACCEPT_ROUTES(0|1)
start_ts() {
    _acc=$1
    [ -x "$TS_HOME/tailscaled" ] && [ -x "$TS_HOME/tailscale" ] || { kps_log "tailscale: binaries not installed"; return 1; }
    if [ ! -s "$CA_BUNDLE" ]; then kps_log "tailscale: no certificate bundle at $CA_BUNDLE, cannot verify the login server"; return 1; fi
    if [ -z "$TS_STATE" ]; then
        TS_STATE=$(pick_state_dir) || { kps_log "tailscale: no folder on the system partition accepts the node's state"; return 1; }
        kps_log "tailscale: node state in $TS_STATE"
    fi
    mkdir -p "$TS_STATE" "$TS_RUN"; chmod 700 "$TS_STATE"
    kps_now > "$STATE/ts-starting"          # if this device hangs, the next run sees this and stops trying
    sync                                    # the marker must reach the disk BEFORE anything that could hang
    kps_log "tailscale: starting the daemon (charging=$(kps_charging && echo yes || echo no), battery=$(kps_battery)%)"
    : > "$TS_LOG"
    SSL_CERT_FILE="$CA_BUNDLE" SSL_CERT_DIR=/nonexistent TS_NO_LOGS_NO_SUPPORT=true nohup "$TS_HOME/tailscaled" --statedir="$TS_STATE" --state="$TS_STATE/tailscaled.state" \
        --socket="$SOCK" --tun=tailscale0 >> "$TS_LOG" 2>&1 &
    echo $! > "$PIDF"
    i=0; while [ $i -lt 20 ] && [ ! -e "$SOCK" ]; do sleep 1; i=$((i + 1)); done
    kps_log "tailscale: daemon pid $(cat "$PIDF" 2>/dev/null), socket after ${i}s: $([ -e "$SOCK" ] && echo yes || echo NO)"
    if [ ! -e "$SOCK" ]; then
        kps_log "tailscale: daemon did not come up"
        tail -n 3 "$TS_LOG" 2>/dev/null | while read -r l; do kps_log "tailscaled: $l"; done
        stop_ts; rm -f "$STATE/ts-starting"; return 1
    fi

    # a one-time key dropped on the user partition is moved to the system partition and removed
    if [ -f "$KPS_HOME/tailscale-authkey.txt" ]; then
        ( umask 077; tr -d ' \r\n' < "$KPS_HOME/tailscale-authkey.txt" > "$TS_STATE/authkey" )
        # best effort only: flash storage may keep old copies, so use a one-time key that expires
        dd if=/dev/zero of="$KPS_HOME/tailscale-authkey.txt" bs=64 count=1 2>/dev/null
        rm -f "$KPS_HOME/tailscale-authkey.txt"
        kps_log "tailscale: sign-in key moved to the system partition"
    fi
    sh_up=true; [ -e "$STATE/ssh-until" ] && sh_up=false     # an open SSH window needs incoming connections
    set -- up --accept-dns=false --netfilter-mode=off --shields-up="$sh_up" --reset --hostname="$(kps_conf TS_HOSTNAME kobo)"
    [ "$_acc" = 1 ] && set -- "$@" --accept-routes
    [ -f "$TS_STATE/authkey" ] && set -- "$@" --auth-key="file:$TS_STATE/authkey"
    kps_log "tailscale: running up (accept-routes=$_acc, key=$([ -f "$TS_STATE/authkey" ] && echo yes || echo no))"
    if timeout 90 "$TS_HOME/tailscale" --socket="$SOCK" "$@" >/dev/null 2>"$STATE/ts-up.err"; then
        for d in $TS_CANDIDATES "$TS_STATE"; do rm -f "$d/authkey"; done
        rm -f "$STATE/ts-starting" "$STATE/ts-up.err"
        if ts_running; then
            hosts_add
            kps_log "tailscale: up (accept-routes=$_acc)"
            return 0
        fi
        kps_log "tailscale: stopped while it was starting; nothing left behind"
        return 1
    fi
    kps_log "tailscale: up failed: $(tail -n 3 "$STATE/ts-up.err" 2>/dev/null | tr '\n' ' ' | cut -c1-300)"
    tail -n 8 "$TS_LOG" 2>/dev/null | while read -r l; do kps_log "tailscaled: $l"; done
    rm -f "$STATE/ts-up.err"
    stop_ts; rm -f "$STATE/ts-starting"
    return 1
}

battery_gate() {
    kps_charging && return 0
    b=$(kps_battery); [ -z "$b" ] && return 0
    [ "$b" -ge "$(kps_conf MIN_BATTERY_TS 30)" ]
}

cmd_auto_up() {
    [ "$(kps_conf TAILSCALE 0)" = 1 ] || return 0
    if [ -e "$STATE/ts-disabled" ]; then kps_log "tailscale: auto-start disabled (tsctl.sh reset clears it)"; return 0; fi
    if [ -e "$STATE/ts-starting" ]; then
        : > "$STATE/ts-disabled"
        kps_log "tailscale: an earlier start did not finish; auto-start disabled until reset"
        return 0
    fi
    at_home; r=$?
    case $r in
        2) kps_log "tailscale: HOME_SUBNETS not set, doing nothing"; return 0 ;;
        0) if ts_running; then stop_ts; fi; kps_log "tailscale: at home, stays off"; return 0 ;;
    esac
    if ts_running; then kps_log "tailscale: already running"; return 0; fi
    battery_gate || { kps_log "tailscale: skipped, battery low"; return 0; }
    start_ts 1
}

cmd_on() {
    force=0; [ "${1:-}" = "--force" ] && force=1
    # The first start of a tunnel can hang some devices, and a frozen device cannot sleep: on a charger that
    # costs nothing, on a healthy battery it is a nuisance. Refuse only when neither holds.
    b=$(kps_battery)
    if [ $force = 0 ] && ! kps_charging && { [ -z "$b" ] || [ "$b" -lt "$(kps_conf MIN_BATTERY_MANUAL 50)" ]; }; then
        echo "refusing: charge the Kobo, or have at least $(kps_conf MIN_BATTERY_MANUAL 50)% battery (now ${b:-unknown}%); or use --force"
        kps_log "tailscale: manual start refused, not charging and battery ${b:-unknown}%"; return 1
    fi
    at_home; r=$?
    acc=0; [ $r = 1 ] && acc=1          # routes are accepted only when known to be away
    if ts_running; then echo "already running"; return 0; fi
    TS_LOG="$STATE/tailscaled.log"          # a by-hand start is a test: keep the daemon's output readable over USB
    if start_ts $acc; then echo "up"; else echo "failed, see the log"; return 1; fi
}

cmd_status() {
    {
        if ts_running; then echo "daemon: running"; else echo "daemon: stopped"; fi
        echo "automatic start enabled: $(kps_conf TAILSCALE 0)"
        [ -e "$STATE/ts-disabled" ] && echo "AUTO-START DISABLED: an earlier start did not finish (tsctl.sh reset)"
        [ -e "$STATE/ts-starting" ] && echo "a start is in progress or did not finish"
        at_home; case $? in 0) echo "location: at home" ;; 1) echo "location: away" ;; *) echo "location: unknown (HOME_SUBNETS not set)" ;; esac
        echo "installed: $(cat "$STATE/installed/tailscale" 2>/dev/null || echo none)"
        if ts_running; then
            "$TS_HOME/tailscale" --socket="$SOCK" ip -4 2>&1 | head -n 1
            "$TS_HOME/tailscale" --socket="$SOCK" status 2>&1 | head -n 6
        fi
    } | tee "$STATE/ts-status.txt"
}

# the tests load the functions without running a command
if [ -n "${KPS_TSCTL_LIB:-}" ]; then return 0 2>/dev/null || exit 0; fi

mkdir -p "$STATE"
case "${1:-}" in
    status) cmd_status; exit 0 ;;
    auto-up|auto-down|on|off|reset) ;;
    *) echo "usage: tsctl.sh auto-up|auto-down|on [--force]|off|status|reset" >&2; exit 2 ;;
esac
# A stop must always be able to interrupt a start that is still waiting for the network, so it takes no lock:
# the start then sees its daemon gone and cleans up after itself.
if [ "$1" = off ]; then stop_ts; echo "stopped"; exit 0; fi
kps_lock tslock || exit 0
trap 'kps_unlock tslock' EXIT INT TERM
rc=0
case "$1" in
    auto-up)   cmd_auto_up ;;                 # the hook never fails because of this: failures are in the log
    auto-down) if ts_running; then stop_ts; fi ;;
    on)        shift; cmd_on "$@"; rc=$? ;;   # a person asked: say whether it worked
    off)       stop_ts; echo "stopped" ;;
    reset)     rm -f "$STATE/ts-disabled" "$STATE/ts-starting"; kps_log "tailscale: guard cleared"; echo "cleared" ;;
esac
exit $rc
