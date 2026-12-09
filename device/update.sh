#!/bin/sh
# The updater. Reads a curated channel manifest, and for each listed component
# downloads, verifies and installs it. It never installs firmware, and never
# installs anything the manifest does not list.
#
#   update.sh               check if due (default every 24 h), then install
#   update.sh --force       check now
#   update.sh --apply-pending   install anything already downloaded and waiting
#
# Manifest (plain text, format=1; signed: SOURCE.sig is an ECDSA/SHA-256 signature of it):
#   format=1
#   serial=<rising number>
#   components=inkaway other
#   inkaway.version=4.7.0-cwng.1
#   inkaway.url=https://.../inkaway-4.7.0-cwng.1.tar.gz
#   inkaway.sha256=<64 hex>
#   inkaway.size=<bytes>
#   inkaway.dest=.adds/koreader/plugins      (below the user partition, inside .adds/)
#   inkaway.top=ink-away.koplugin            (the one folder the archive holds)
#   inkaway.alias=ts                         (optional: install that folder under this name, so a
#                                             versioned folder name never piles up old copies)
#   inkaway.needs_koreader_stopped=1
#   inkaway.needs_home=1                     (optional: a large download, fetched only at home; needs HOME_SUBNETS)

DIR=$(cd "$(dirname "$0")" && pwd)
. "$DIR/lib.sh"

FORCE=0; PENDING_ONLY=0
for a in "$@"; do
    case "$a" in
        --force) FORCE=1 ;;
        --apply-pending) PENDING_ONLY=1 ;;
    esac
done

valid_name() { case "$1" in ''|*[!a-z0-9_-]*) return 1 ;; esac; }
valid_top()  { case "$1" in ''|.|..|*/*|*[!A-Za-z0-9._-]*) return 1 ;; esac; }
valid_dest() {
    case "$1" in
        .adds/*) ;;
        *) return 1 ;;
    esac
    case "$1" in */../*|*/..|*//*) return 1 ;; esac
}

is_due() {
    [ "$FORCE" = 1 ] && return 0
    now=$(kps_now)
    last=$(cat "$STATE/last-ok" 2>/dev/null || echo 0)
    fail=$(cat "$STATE/last-fail" 2>/dev/null || echo 0)
    hours=$(kps_conf CHECK_HOURS 24)
    [ "$last" -gt "$now" ] && return 0                          # clock went backwards
    if [ "$fail" -gt "$last" ] && [ $((now - fail)) -lt 7200 ] && [ "$now" -ge "$fail" ]; then
        return 1                                               # a failure: wait two hours
    fi
    [ $((now - last)) -ge $((hours * 3600)) ]
}

battery_ok() {
    kps_charging && return 0
    b=$(kps_battery)
    [ -z "$b" ] && return 0
    [ "$b" -ge "$(kps_conf MIN_BATTERY 40)" ]
}

# The archive must hold only $top/..., no absolute path, no "..".
archive_ok() {
    tar -tzf "$1" > "$STATE/list.txt" 2>/dev/null || return 1
    [ -s "$STATE/list.txt" ] || return 1
    while IFS= read -r p; do
        case "$p" in
            /*|*..*) return 1 ;;
            "$2"|"$2"/*|"./$2"|"./$2"/*) ;;
            *) return 1 ;;
        esac
    done < "$STATE/list.txt"
    rm -f "$STATE/list.txt"
    return 0
}

# Move a staged component into place; keep the one before it for a rollback.
apply_pending() {
    n=$1; p="$STATE/pending/$n"
    [ -d "$p/tree" ] || return 1
    ver=$(cat "$p/version"); top=$(cat "$p/top"); dest=$(cat "$p/dest")
    valid_name "$n" && valid_top "$top" && valid_dest "$dest" || return 1
    alias=$(cat "$p/alias" 2>/dev/null)
    if [ -n "$alias" ]; then valid_top "$alias" || return 1; else alias=$top; fi
    target="$KPS_ONBOARD/$dest/$alias"
    mkdir -p "$KPS_ONBOARD/$dest" "$STATE/prev" "$STATE/installed"
    rm -rf "$STATE/prev/$n"
    if [ -e "$target" ]; then mv "$target" "$STATE/prev/$n" || return 1; fi
    if ! mv "$p/tree/$top" "$target"; then
        kps_log "$n: could not move into place, restoring"
        [ -e "$STATE/prev/$n" ] && mv "$STATE/prev/$n" "$target"
        return 1
    fi
    echo "$ver" > "$STATE/installed/$n"
    rm -rf "$p"
    kps_log "$n: installed $ver"
}

# Download, verify and unpack one component into state/pending.
stage_component() {
    m=$1; n=$2
    ver=$(kps_mget "$m" "$n.version"); url=$(kps_mget "$m" "$n.url")
    sum=$(kps_mget "$m" "$n.sha256"); size=$(kps_mget "$m" "$n.size")
    dest=$(kps_mget "$m" "$n.dest"); top=$(kps_mget "$m" "$n.top")
    valid_name "$n" && valid_top "$top" && valid_dest "$dest" || { kps_log "$n: bad manifest fields"; return 1; }
    [ -n "$ver" ] && [ -n "$url" ] || { kps_log "$n: bad manifest fields"; return 1; }
    case "$sum" in *[!0-9a-f]*|'') kps_log "$n: bad sha256"; return 1 ;; esac
    [ "${#sum}" -eq 64 ] || { kps_log "$n: bad sha256"; return 1; }

    have=$(cat "$STATE/installed/$n" 2>/dev/null)
    [ "$have" = "$ver" ] && return 0
    [ "$(cat "$STATE/pending/$n/version" 2>/dev/null)" = "$ver" ] && return 0

    # a large download waits until the Kobo is on the home network: no hotspot data, no surprise
    if [ "$(kps_mget "$m" "$n.needs_home")" = 1 ]; then
        at_home || { kps_log "$n: $ver deferred until the Kobo is at home (large download)"; return 0; }
    fi

    mkdir -p "$STATE/dl"
    f="$STATE/dl/$n.tgz"; rm -f "$f"
    kps_fetch "$url" "$f" || { kps_log "$n: download failed"; return 1; }
    [ -z "$size" ] || [ "$(wc -c < "$f")" -eq "$size" ] || { kps_log "$n: wrong size"; rm -f "$f"; return 1; }
    [ "$(kps_sha256 "$f")" = "$sum" ] || { kps_log "$n: checksum mismatch, discarded"; rm -f "$f"; return 1; }
    archive_ok "$f" "$top" || { kps_log "$n: archive layout refused"; rm -f "$f"; return 1; }

    rm -rf "$STATE/pending/$n"; mkdir -p "$STATE/pending/$n/tree"
    tar -xzf "$f" -C "$STATE/pending/$n/tree" || { kps_log "$n: unpack failed"; rm -rf "$STATE/pending/$n"; return 1; }
    [ -d "$STATE/pending/$n/tree/$top" ] || { kps_log "$n: archive lacks $top"; rm -rf "$STATE/pending/$n"; return 1; }
    echo "$ver" > "$STATE/pending/$n/version"; echo "$top" > "$STATE/pending/$n/top"; echo "$dest" > "$STATE/pending/$n/dest"
    al=$(kps_mget "$m" "$n.alias")
    if [ -n "$al" ]; then valid_top "$al" || { kps_log "$n: bad alias"; rm -rf "$STATE/pending/$n"; return 1; }; echo "$al" > "$STATE/pending/$n/alias"; fi
    [ "$(kps_mget "$m" "$n.needs_koreader_stopped")" = 1 ] && : > "$STATE/pending/$n/needs-stop"
    rm -f "$f"
    kps_log "$n: $ver downloaded and verified"
}

apply_all_pending() {
    [ -d "$STATE/pending" ] || return 0
    for p in "$STATE"/pending/*; do
        [ -d "$p" ] || continue
        n=$(basename "$p")
        if [ -e "$p/needs-stop" ] && kps_koreader_running; then
            kps_log "$n: waiting, KOReader is open (installs when it is closed)"
            continue
        fi
        apply_pending "$n" || kps_log "$n: install failed"
    done
}

write_status() {
    {
        echo "checked: $(date '+%Y-%m-%d %H:%M' 2>/dev/null)"
        for f in "$STATE"/installed/*; do
            if [ -f "$f" ]; then echo "$(basename "$f"): $(cat "$f")"; fi
        done
        for p in "$STATE"/pending/*; do
            if [ -d "$p" ]; then echo "waiting: $(basename "$p") $(cat "$p/version")"; fi
        done
    } > "$STATE/status.txt" 2>/dev/null
    return 0    # a glob with no match must not become the exit status of the whole run
}

kps_lock || exit 0
trap 'kps_unlock' EXIT INT TERM

if [ "$PENDING_ONLY" = 1 ]; then
    apply_all_pending; write_status; exit 0
fi

is_due || { kps_log "update: not due yet"; exit 0; }
battery_ok || { kps_log "skipped: battery low"; exit 0; }

src=$(kps_conf SOURCE "")
[ -n "$src" ] || { kps_log "no SOURCE in update.conf"; exit 0; }
mkdir -p "$STATE"
m="$STATE/manifest.new"; rm -f "$m"
if ! kps_fetch "$src" "$m"; then
    kps_log "manifest fetch failed"; kps_now > "$STATE/last-fail"; exit 0
fi
if [ "$(head -n1 "$m" | tr -d '\r')" != "format=1" ]; then
    kps_log "manifest refused: unknown format"; rm -f "$m"; kps_now > "$STATE/last-fail"; exit 0
fi

# The manifest must be signed by the owner's key (pubkey.pem on this device); the transport is not
# trusted, because this Kobo's wget does not check server certificates. A signed manifest also
# carries a serial that only rises, so an old signed manifest cannot be replayed.
pub="$KPS_HOME/pubkey.pem"
refuse() { kps_log "manifest refused: $1"; rm -f "$m" "$STATE/manifest.sig.new"; kps_now > "$STATE/last-fail"; exit 0; }
if [ -f "$pub" ]; then
    sig="$STATE/manifest.sig.new"; rm -f "$sig"
    kps_fetch "$src.sig" "$sig" || refuse "signature file not found"
    openssl dgst -sha256 -verify "$pub" -signature "$sig" "$m" >/dev/null 2>&1 || refuse "signature does not verify"
    rm -f "$sig"
    serial=$(kps_mget "$m" serial)
    case "$serial" in ''|*[!0-9]*) refuse "signed manifest has no serial" ;; esac
    have=$(cat "$STATE/serial" 2>/dev/null || echo 0)
    [ "$serial" -ge "$have" ] || refuse "older than one already accepted (replay)"
    echo "$serial" > "$STATE/serial"
    kps_log "manifest signature verified (serial $serial)"
elif [ "$(kps_conf ALLOW_UNSIGNED 0)" != 1 ]; then
    refuse "no pubkey.pem on this device, so nothing can be verified (stage.sh installs it)"
fi

allowed=$(kps_conf COMPONENTS "")          # empty = everything the manifest lists
for n in $(kps_mget "$m" components); do
    if [ -n "$allowed" ]; then
        case " $allowed " in *" $n "*) ;; *) continue ;; esac
    fi
    stage_component "$m" "$n" || kps_now > "$STATE/last-fail"
done
apply_all_pending
mv "$m" "$STATE/manifest.txt"
kps_now > "$STATE/last-ok"
kps_log "check finished"
write_status
exit 0
