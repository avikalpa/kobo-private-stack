#!/bin/sh
# A remote-access WINDOW, not a resident service. It starts KOReader's own dropbear (key login only, never a
# password) for SSH_MINUTES (15), and closes by itself when the time is up or the Wi-Fi goes away. It exists so the
# device can be maintained without a USB cable; it is never started automatically.
#
#   sshctl.sh on [MINUTES]   open the window (refuses without an authorized key or without a Wi-Fi address).
#                            Default SSH_MINUTES=240 (a battery safety cap for long sessions); 0 = until closed or the Wi-Fi goes.
#   sshctl.sh off            close it
#   sshctl.sh expire         (internal) close it if its time is up, otherwise wait for the rest
#   sshctl.sh line           one status line
DIR=${KPS_SSHCTL_DIR:-$(cd "$(dirname "$0")" && pwd)}
. "$DIR/lib.sh"

SSH_PORT=$(kps_conf SSH_PORT 2222)
KDIR="${KPS_KOREADER_DIR:-$KPS_ONBOARD/.adds/koreader}"
DROPBEAR="${KPS_DROPBEAR:-$KDIR/dropbear}"
SSH_PIDF="${KPS_SSH_PID:-/tmp/kps-dropbear.pid}"
SSH_UNTIL="$STATE/ssh-until"
SSH_LOG="$STATE/dropbear.log"
NETSTAT="${KPS_NETSTAT:-netstat}"
TS_SOCK="${KPS_TS_RUN:-/var/run/tailscale}/tailscaled.sock"

# Tailscale runs with incoming connections blocked (shields-up). An SSH window over the tailnet needs them allowed
# for as long as it is open; the access rules decide who may then connect. Restored when the window closes.
ts_shields() {
    [ -e "$TS_SOCK" ] && [ -x "$KPS_HOME/ts/tailscale" ] || return 0
    timeout 8 "$KPS_HOME/ts/tailscale" --socket="$TS_SOCK" set --shields-up="$1" >/dev/null 2>&1
}

ssh_pid() { _sp=$(cat "$SSH_PIDF" 2>/dev/null); case "$_sp" in ""|*[!0-9]*) return 1 ;; esac; echo "$_sp"; }

# KOReader's own "SSH server" switch starts the same dropbear on the same port but keeps its own pid file, so
# each switch alone would misread the other's server as "off". Any dropbear serving our port counts as SSH.
# (KPS_PROC replaces /proc in tests.)
other_ssh_pids() {
    for _d in "${KPS_PROC:-/proc}"/[0-9]*; do
        _c=$(tr '\0' ' ' < "$_d/cmdline" 2>/dev/null) || continue
        case "$_c" in *dropbear*" -p $SSH_PORT"*|*dropbear*" -p$SSH_PORT"*) kill -0 "${_d##*/}" 2>/dev/null && echo "${_d##*/}" ;; esac
    done
}
ssh_running() {
    _sr=$(ssh_pid) && kill -0 "$_sr" 2>/dev/null && return 0
    [ -n "$(other_ssh_pids)" ]
}

ssh_stop() {
    _own=$(ssh_pid) && kill "$_own" 2>/dev/null
    for _o in $(other_ssh_pids); do kill "$_o" 2>/dev/null; done
    rm -f "$SSH_PIDF" "$SSH_UNTIL"
    ts_shields true
    kps_log "ssh: window closed"
}

# Is something really listening on the port? (BusyBox netstat; when the applet is missing, trust the process)
port_listening() {
    [ -n "${KPS_SKIP_PORT_CHECK:-}" ] && return 0
    command -v "$NETSTAT" >/dev/null 2>&1 || return 0
    "$NETSTAT" -ltn 2>/dev/null | grep -q ":$SSH_PORT "
}

ssh_start() {
    mins=${1:-$(kps_conf SSH_MINUTES 240)}
    case "$mins" in ""|*[!0-9]*) mins=240 ;; esac
    if ssh_running; then :; else
        [ -x "$DROPBEAR" ] || { echo "SSH: dropbear not found ($DROPBEAR)"; return 1; }
        [ -s "$KDIR/settings/SSH/authorized_keys" ] || { echo "SSH: no authorized key, so it will not start (a password login is never offered)"; kps_log "ssh: refused, no authorized key"; return 1; }
        local_addrs | grep -q . || { echo "SSH: no Wi-Fi address; turn Wi-Fi on first"; return 1; }
        # a pseudo-terminal device is needed for a shell; Kobo's init does not always set it up
        [ -d /dev/pts ] || { mkdir -p /dev/pts 2>/dev/null; mount -t devpts devpts /dev/pts 2>/dev/null; }
        # key login only (-s), host keys made on first use (-R), log to stderr and not to the screen (-E)
        : > "$SSH_LOG"
        ( cd "$KDIR" && "$DROPBEAR" -E -R -s -p "$SSH_PORT" -P "$SSH_PIDF" ) >> "$SSH_LOG" 2>&1 \
            || { echo "SSH: could not start dropbear"; tail -n 2 "$SSH_LOG" 2>/dev/null; kps_log "ssh: dropbear failed to start: $(tail -n 1 "$SSH_LOG" 2>/dev/null)"; return 1; }
        i=0; while [ $i -lt 4 ] && ! { ssh_running && port_listening; }; do sleep 1; i=$((i + 1)); done
        if ! { ssh_running && port_listening; }; then
            echo "SSH: started but nothing is listening on port $SSH_PORT"
            tail -n 2 "$SSH_LOG" 2>/dev/null
            kps_log "ssh: not listening after start (pid $(cat "$SSH_PIDF" 2>/dev/null)): $(tail -n 1 "$SSH_LOG" 2>/dev/null)"
            ssh_stop; return 1
        fi
        kps_log "ssh: window opened on port $SSH_PORT for $mins min (0 = until closed)"
    fi
    if [ "$mins" -gt 0 ]; then
        echo $(( $(kps_now) + mins * 60 )) > "$SSH_UNTIL"
        # the window closes by itself, even if nobody ever connects
        nohup sh -c "sleep $((mins * 60 + 2)); exec sh '$DIR/sshctl.sh' expire" >/dev/null 2>&1 </dev/null &
    else
        echo 0 > "$SSH_UNTIL"
    fi
    ts_shields false
    return 0
}

ssh_expire() {
    ssh_running || { rm -f "$SSH_UNTIL"; return 0; }
    until=$(cat "$SSH_UNTIL" 2>/dev/null); case "$until" in ""|*[!0-9]*) until=0 ;; esac
    [ "$until" -eq 0 ] && return 0                              # no time limit was asked for
    if [ "$(kps_now)" -ge "$until" ]; then ssh_stop; fi        # a later "on" moved the time: the newer timer closes it
}

ssh_line() {
    if ssh_running; then
        until=$(cat "$SSH_UNTIL" 2>/dev/null); case "$until" in ""|*[!0-9]*) until=0 ;; esac
        a=$(local_addrs | head -n 1 | awk '{print $2}')
        if [ "$until" -eq 0 ]; then lefttxt="until you turn it off"; else
            left=$(( (until - $(kps_now) + 59) / 60 )); [ $left -lt 0 ] && left=0; lefttxt="${left} min left"; fi
        echo "SSH: ON, $lefttxt. ssh -p $SSH_PORT root@${a:-?}"
    else
        echo "SSH: off"
    fi
}

# the tests load the functions without running a command
if [ -n "${KPS_SSHCTL_LIB:-}" ]; then return 0 2>/dev/null || exit 0; fi

mkdir -p "$STATE"
case "${1:-}" in
    on)     shift; ssh_start "$@"; rc=$?; ssh_line; exit $rc ;;
    off)    ssh_stop >/dev/null; echo "SSH: off"; exit 0 ;;
    expire) ssh_expire; exit 0 ;;
    line)   ssh_line; exit 0 ;;
    *)      echo "usage: sshctl.sh on [minutes]|off|line" >&2; exit 2 ;;
esac
