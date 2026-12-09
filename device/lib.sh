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

# One run at a time. A lock whose process is gone is taken over.
kps_lock() {
    mkdir -p "$STATE"
    if mkdir "$STATE/lock" 2>/dev/null; then echo $$ > "$STATE/lock/pid"; return 0; fi
    p=$(cat "$STATE/lock/pid" 2>/dev/null)
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then return 1; fi
    rm -rf "$STATE/lock"
    mkdir "$STATE/lock" 2>/dev/null && echo $$ > "$STATE/lock/pid"
}
kps_unlock() { rm -rf "$STATE/lock"; }

# kps_mget FILE KEY: first KEY=value line, without a trailing CR.
kps_mget() { grep -m1 "^$2=" "$1" | cut -d= -f2- | tr -d '\r'; }
