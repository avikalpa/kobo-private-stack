#!/bin/sh
# Shared helpers. POSIX sh that runs under BusyBox ash on a Kobo; no bashisms.
# Every path is overridable by environment so the tests can run in a sandbox.

: "${KPS_HOME:=/mnt/onboard/.adds/kobo-private-stack}"
: "${KPS_ONBOARD:=/mnt/onboard}"
STATE="$KPS_HOME/state"
LOG="$STATE/log.txt"

kps_now() { if [ -n "${KPS_NOW:-}" ]; then echo "$KPS_NOW"; else date +%s; fi; }

kps_log() {
    mkdir -p "$STATE"
    # keep the log small: it lives on the user partition
    if [ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt 65536 ]; then mv "$LOG" "$LOG.1"; fi
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"
    sync        # a device that freezes or is force-restarted must not lose the line that explains why
}

# kps_conf KEY DEFAULT: KEY=value from update.conf, else the default.
kps_conf() {
    v=""
    if [ -f "$KPS_HOME/update.conf" ]; then
        v=$(grep -m1 "^$1=" "$KPS_HOME/update.conf" | cut -d= -f2- | tr -d '\r')
    fi
    if [ -n "$v" ]; then echo "$v"; else echo "$2"; fi
}

# kps_fetch URL DEST: https only (file:// is allowed for the tests). The Kobo has no curl, so
# BusyBox/GNU wget is the real path; KPS_FETCHER=wget|curl forces one and KPS_WGET names the wget to run (tests).
# Variables here are prefixed _k: this runs inside callers that use short names like f and n.
kps_fetch() {
    case "$1" in
        https://*|file://*) ;;
        *) kps_log "refusing non-https url"; return 1 ;;
    esac
    _kf=${KPS_FETCHER:-}
    if [ -z "$_kf" ]; then
        if command -v curl >/dev/null 2>&1; then _kf=curl; else _kf=wget; fi
    fi
    if [ "$_kf" = curl ]; then
        curl -fsS --proto '=https,file' --max-time 180 --retry 2 -o "$2" "$1"
        return $?
    fi
    # wget: refuse an https -> http redirect where the build can say so, and try twice
    _kx=""
    _kw=${KPS_WGET:-wget}
    "$_kw" --help 2>&1 | grep -q -- '--https-only' && _kx="--https-only"
    _kn=0
    while [ $_kn -lt 2 ]; do
        # shellcheck disable=SC2086
        "$_kw" -q -T 120 $_kx -O "$2" "$1" && return 0
        rm -f "$2"; _kn=$((_kn + 1)); sleep 3
    done
    return 1
}

kps_sha256() { sha256sum "$1" | cut -d' ' -f1; }

# Battery percentage, empty when unknown. KPS_BATTERY overrides (tests).
kps_battery() {
    if [ -n "${KPS_BATTERY:-}" ]; then echo "$KPS_BATTERY"; return; fi
    for f in /sys/class/power_supply/*/capacity; do
        [ -r "$f" ] && { cat "$f"; return; }
    done
}
kps_charging() {
    if [ -n "${KPS_CHARGING:-}" ]; then [ "$KPS_CHARGING" = 1 ]; return; fi
    for f in /sys/class/power_supply/*/status; do
        [ -r "$f" ] && grep -qi '^charging' "$f" && return 0
    done
    return 1
}

kps_koreader_running() {
    if [ -n "${KPS_KOREADER_RUNNING:-}" ]; then [ "$KPS_KOREADER_RUNNING" = 1 ]; return; fi
    ps w 2>/dev/null | grep -q '[r]eader\.lua'
}

# One run at a time, per name (default "lock"). A lock whose process is gone is taken over.
kps_lock() {
    _kl="$STATE/${1:-lock}"
    mkdir -p "$STATE"
    if mkdir "$_kl" 2>/dev/null; then echo $$ > "$_kl/pid"; return 0; fi
    _kp=$(cat "$_kl/pid" 2>/dev/null)
    if [ -n "$_kp" ] && kill -0 "$_kp" 2>/dev/null; then return 1; fi
    rm -rf "$_kl"
    mkdir "$_kl" 2>/dev/null && echo $$ > "$_kl/pid"
}
kps_unlock() { rm -rf "$STATE/${1:-lock}"; }

# kps_mget FILE KEY: first KEY=value line, without a trailing CR.
kps_mget() { grep -m1 "^$2=" "$1" | cut -d= -f2- | tr -d '\r'; }

IPC="${KPS_IP:-ip}"                                 # tests replace it: they must never touch a real interface

octet() { echo "$1" | cut -d. -f"$2"; }

# in_subnet IP CIDR, using only small integers (a 32-bit shell cannot hold 2^32)
in_subnet() {
    _ip=$1; _base=${2%/*}; _bits=${2#*/}
    _i=1
    while [ $_i -le 4 ]; do
        _rem=$((_bits - 8 * (_i - 1)))
        if [ $_rem -ge 8 ]; then _m=255; elif [ $_rem -le 0 ]; then _m=0; else _m=$(( (255 << (8 - _rem)) & 255 )); fi
        [ $(( $(octet "$_ip" $_i) & _m )) -eq $(( $(octet "$_base" $_i) & _m )) ] || return 1
        _i=$((_i + 1))
    done
    return 0
}

# lines "IFACE ADDR" for IPv4 addresses, without loopback and the tailnet interface
local_addrs() {
    if [ -n "${KPS_IP_ADDRS:-}" ]; then grep -v -E '^(lo|tailscale0) ' "$KPS_IP_ADDRS"; return; fi
    $IPC -4 -o addr show 2>/dev/null | awk '{split($4,a,"/"); print $2, a[1]}' | grep -v -E '^(lo|tailscale0) '
}

# The name of the Wi-Fi network the Kobo is joined to (empty when unknown). KOReader's own Kobo code asks
# wpa_supplicant the same way. KPS_SSID overrides it for tests ("-" means "unknown").
wifi_ssid() {
    if [ -n "${KPS_SSID:-}" ]; then [ "$KPS_SSID" = "-" ] || echo "$KPS_SSID"; return 0; fi
    command -v wpa_cli >/dev/null 2>&1 || return 0
    timeout 3 wpa_cli -i "${KPS_WLAN:-wlan0}" status 2>/dev/null | sed -n 's/^ssid=//p' | head -n 1
}

# Home or away. With HOME_SSIDS set (comma separated network names), the network NAME decides, because a
# private address range proves nothing: cafes, hotels and friends' routers reuse 192.168.0.x and 192.168.1.x.
# The address range (HOME_SUBNETS) is then only a fallback for when the name cannot be read.
# Returns 0 at home, 1 away, 2 unknown (nothing configured).
# The loop variable is prefixed: the updater calls this while its own $n names the component being installed.
at_home() {
    ssids=$(kps_conf HOME_SSIDS "")
    subs=$(kps_conf HOME_SUBNETS "")
    if [ -n "$ssids" ]; then
        cur=$(wifi_ssid)
        if [ -n "$cur" ]; then
            old_ifs=$IFS; IFS=,
            for _kh in $ssids; do IFS=$old_ifs; [ "$_kh" = "$cur" ] && return 0; IFS=,; done
            IFS=$old_ifs
            return 1
        fi
    fi
    [ -n "$subs" ] || return 2
    for cidr in $(echo "$subs" | tr ',' ' '); do
        local_addrs | while read -r _if _a; do in_subnet "$_a" "$cidr" && echo yes; done | grep -q yes && return 0
    done
    return 1
}
