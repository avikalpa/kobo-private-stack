#!/bin/sh
# Read-only report of what this Kobo offers, written to state/preflight.txt.
# It changes nothing and starts nothing. It answers: does this device have the
# tools the updater needs, and can it run a Tailscale tunnel at all?
DIR=$(cd "$(dirname "$0")" && pwd)
. "$DIR/lib.sh"
mkdir -p "$STATE"
OUT="$STATE/preflight.txt"

have() { command -v "$1" >/dev/null 2>&1 && echo "yes  $1 ($(command -v "$1"))" || echo "NO   $1"; }

{
    echo "preflight $(date '+%Y-%m-%d %H:%M:%S')"
    echo "== kernel and firmware"
    uname -a
    cat /mnt/onboard/.kobo/version 2>/dev/null | cut -d, -f2-
    echo "== tunnel device"
    ls -l /dev/net/tun 2>&1
    grep -E '^(tun|wireguard)' /proc/modules 2>&1
    ls /lib/modules/*/kernel/drivers/net 2>/dev/null | head -20
    if [ -r /proc/config.gz ]; then
        zcat /proc/config.gz 2>/dev/null | grep -E 'CONFIG_(TUN|WIREGUARD|NETFILTER|IP_ADVANCED_ROUTER|IP_MULTIPLE_TABLES|NF_TABLES)\b'
    else
        echo "no /proc/config.gz"
    fi
    echo "== network tools"
    for t in curl wget tar sha256sum ip ifconfig iptables ps pgrep nohup timeout zcat unzip openssl busybox; do have "$t"; done
    echo "== https client"
    ls -l "$(command -v wget)" 2>&1
    wget --version 2>&1 | head -1
    wget --help 2>&1 | head -2
    echo "ca files: $(ls /etc/ssl/certs 2>/dev/null | wc -l)"
    openssl version 2>&1
    if [ -z "${KPS_NO_NET:-}" ]; then
        URL=https://raw.githubusercontent.com/avikalpa/kobo-private-stack/main/README.md
        wget -q -T 20 -O /dev/null "$URL" > "$STATE/probe.txt" 2>&1; rc=$?
        tail -n 2 "$STATE/probe.txt"
        echo "https fetch works: rc=$rc"
        # With NO trusted certificate authorities a client that checks certificates MUST fail. If this
        # succeeds, the client is not checking, and https only hides the traffic from onlookers.
        wget -q -T 20 -O /dev/null --ca-certificate=/dev/null --ca-directory=/nonexistent "$URL" > "$STATE/probe.txt" 2>&1; rc=$?
        tail -n 2 "$STATE/probe.txt"
        rm -f "$STATE/probe.txt"
        echo "no-CA fetch: rc=$rc (0 = NOT checking certificates; non-zero with a certificate message = checking; non-zero with an unknown-option message = cannot tell)"
    else
        echo "network probes skipped"
    fi
    echo "== signature check on this device (a good pair must pass, a tampered copy must fail)"
    if [ -f "$KPS_HOME/pubkey.pem" ] && [ -f "$KPS_HOME/selftest/manifest.txt" ] && [ -f "$KPS_HOME/selftest/manifest.txt.sig" ]; then
        openssl dgst -sha256 -verify "$KPS_HOME/pubkey.pem" -signature "$KPS_HOME/selftest/manifest.txt.sig" "$KPS_HOME/selftest/manifest.txt" > "$STATE/sig-good.txt" 2>&1; g=$?
        cp "$KPS_HOME/selftest/manifest.txt" "$STATE/sig-tampered.txt"; echo "x" >> "$STATE/sig-tampered.txt"
        openssl dgst -sha256 -verify "$KPS_HOME/pubkey.pem" -signature "$KPS_HOME/selftest/manifest.txt.sig" "$STATE/sig-tampered.txt" > "$STATE/sig-bad.txt" 2>&1; b=$?
        echo "good pair: rc=$g ($(head -c 40 "$STATE/sig-good.txt" | tr -d '\n'))"
        echo "tampered:  rc=$b ($(head -c 40 "$STATE/sig-bad.txt" | tr -d '\n'))"
        if [ "$g" -eq 0 ] && [ "$b" -ne 0 ]; then echo "SIGNATURE CHECK: PASS"; else echo "SIGNATURE CHECK: FAIL"; fi
        rm -f "$STATE/sig-good.txt" "$STATE/sig-bad.txt" "$STATE/sig-tampered.txt"
    else
        echo "no selftest files or public key on this device"
    fi
    echo "== tailscale programs (run with --version only: no tunnel is created)"
    for b in tailscale tailscaled; do
        if [ -e "$KPS_HOME/ts/$b" ]; then
            if [ -x "$KPS_HOME/ts/$b" ]; then ex=executable; else ex="NOT executable"; fi
            echo "$b: $ex; $(ls -l "$KPS_HOME/ts/$b" | awk '{print $1, $5}')"
            timeout 20 "$KPS_HOME/ts/$b" --version > "$STATE/ver.txt" 2>&1; echo "  --version rc=$? : $(head -n 1 "$STATE/ver.txt" | cut -c1-60)"
            rm -f "$STATE/ver.txt"
        else
            echo "$b: not installed"
        fi
    done
    CB="$KPS_ONBOARD/.adds/koreader/data/ca-bundle.crt"
    if [ -s "$CB" ]; then echo "certificate bundle for tailscaled: $CB ($(grep -c "BEGIN CERTIFICATE" "$CB") certificates)"; else echo "certificate bundle for tailscaled: MISSING ($CB)"; fi
    echo "tun device mode: $(ls -l /dev/net/tun 2>&1 | awk '{print $1, $3}')"
    echo "== space"
    df -h / /mnt/onboard /tmp 2>&1
    echo "== where Tailscale could keep its state (free space and filesystem)"
    for d in /var/lib /var /usr/local /etc /var/lib/tailscale; do
        [ -d "$d" ] && echo "$d: $(df -P "$d" 2>/dev/null | tail -n 1 | awk '{print $1, "avail=" $4 "K", "mount=" $6}')"
    done
    grep -E ' (/var|/var/lib|/usr|/usr/local|/etc) ' /proc/mounts
    echo "== mounts (noexec matters for scripts and binaries)"
    grep -E ' (/|/mnt/onboard|/tmp) ' /proc/mounts
    echo "== power"
    for d in /sys/class/power_supply/*; do
        [ -d "$d" ] && echo "$(basename "$d") capacity=$(cat "$d/capacity" 2>/dev/null) status=$(cat "$d/status" 2>/dev/null)"
    done
    echo "== wifi interface (no names or keys)"
    ip -br link 2>/dev/null | cut -d' ' -f1,2
    echo "== clock"
    date
    echo "== running (names only)"
    ps w 2>/dev/null | awk '{print $5}' | sort | uniq -c | sort -rn | head -15
    echo "== udev rule installed"
    for r in /etc/udev/rules.d/*stack*; do [ -e "$r" ] && ls -l "$r"; done
} > "$OUT" 2>&1
kps_log "preflight written"
exit 0
