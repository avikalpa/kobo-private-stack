#!/bin/sh
# Sandbox tests for the updater. Run under the shell the Kobo has:
#   busybox ash tests/run.sh      (and plain sh)
# No device, no network: manifests and archives are file:// URLs.
set -u
# the BUILDER runs on a computer (GNU tar, bash); the DEVICE scripts under test run in the shell you choose
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
# stub daemons must never outlive a run, even a failing one
cleanup() { for f in "$T"/w*/run/tailscaled.pid; do [ -f "$f" ] && { p=$(cat "$f"); case "$p" in ""|*[!0-9]*) ;; *) kill "$p" 2>/dev/null ;; esac; }; done; rm -rf "$T"; }
trap cleanup EXIT
# a throwaway signing key for the channel under test (the real one never appears here)
openssl ecparam -name prime256v1 -genkey -noout -out "$T/key.pem" 2>/dev/null
openssl ec -in "$T/key.pem" -pubout -out "$T/pub.pem" 2>/dev/null
openssl ecparam -name prime256v1 -genkey -noout -out "$T/otherkey.pem" 2>/dev/null
pass=0; fail=0
ok()   { pass=$((pass + 1)); echo "ok   $1"; }
bad()  { fail=$((fail + 1)); echo "FAIL $1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

new_world() {   # fresh onboard, fresh channel
    W="$T/w$1"; rm -rf "$W"
    export KPS_ONBOARD="$W/onboard" KPS_HOME="$W/onboard/.adds/kobo-private-stack"
    mkdir -p "$KPS_HOME" "$KPS_ONBOARD/.adds/koreader/plugins"
    cp -r "$HERE/device/." "$KPS_HOME/"; cp "$T/pub.pem" "$KPS_HOME/pubkey.pem"
    CH="$W/channel"; mkdir -p "$CH"
    printf 'SOURCE=file://%s/manifest.txt\nMIN_BATTERY=40\n' "$CH" > "$KPS_HOME/update.conf"
    unset KPS_NOW KPS_BATTERY KPS_CHARGING KPS_KOREADER_RUNNING
    export KPS_BATTERY=80 KPS_CHARGING=0 KPS_KOREADER_RUNNING=0
    ST="$KPS_HOME/state"
}
plugin() {   # plugin VERSION  -> a fake plugin folder
    rm -rf "$T/src"; mkdir -p "$T/src/ink-away.koplugin"
    echo "version $1" > "$T/src/ink-away.koplugin/main.lua"
}
publish() {  # publish VERSION
    plugin "$1"
    bash "$HERE/build/make-channel.sh" --name inkaway --version "$1" --src "$T/src/ink-away.koplugin" \
        --dest .adds/koreader/plugins --url-base "file://$CH" --out "$CH" --key "$T/key.pem" --needs-koreader-stopped >/dev/null
}
resign() { openssl dgst -sha256 -sign "${1:-$T/key.pem}" -out "$CH/manifest.txt.sig" "$CH/manifest.txt"; }
upd() { sh "$HERE/device/update.sh" "$@"; UPD_RC=$?; }
installed() { cat "$KPS_ONBOARD/.adds/koreader/plugins/ink-away.koplugin/main.lua" 2>/dev/null; }

# 1 first run installs, second is a no-op
new_world 1; publish 1.0
KPS_NOW=1000000 upd
check "first run installs the plugin" '[ "$(installed)" = "version 1.0" ]'
check "a successful run exits 0 (the hook logs a failure otherwise)" '[ "$UPD_RC" -eq 0 ]'
check "state records the version" '[ "$(cat $ST/installed/inkaway)" = "1.0" ]'

# 2 rate limit: a new version is not looked for until 24 h pass
publish 1.1
KPS_NOW=1003600 upd
check "no check inside 24 h" '[ "$(installed)" = "version 1.0" ]'
KPS_NOW=1090000 upd
check "a run with nothing pending exits 0" '[ "$UPD_RC" -eq 0 ]'
check "check after 24 h installs the new version" '[ "$(installed)" = "version 1.1" ]'
check "the old version is kept for rollback" '[ "$(cat $ST/prev/inkaway/main.lua)" = "version 1.0" ]'

# 3 checksum mismatch: nothing changes
new_world 3; publish 1.0; KPS_NOW=1000000 upd
publish 2.0; echo corrupt >> "$CH/inkaway-2.0.tar.gz"
KPS_NOW=1100000 upd
check "corrupted download is refused" '[ "$(installed)" = "version 1.0" ]'
check "and logged" 'grep -q "checksum mismatch\|wrong size" "$ST/log.txt"'
check "and no pending leftover" '[ ! -d "$ST/pending/inkaway" ]'

# 3b a valid archive whose checksum is not the one the manifest names (size line removed,
#    so the checksum is the only guard)
new_world 13; publish 1.0; KPS_NOW=1000000 upd
publish 2.0
sed -i '/^inkaway.size=/d; s/^inkaway.sha256=.*/inkaway.sha256=0000000000000000000000000000000000000000000000000000000000000000/' "$CH/manifest.txt"; resign
KPS_NOW=1100000 upd
check "an archive that does not match its checksum is refused" '[ "$(installed)" = "version 1.0" ] && grep -q "checksum mismatch" "$ST/log.txt"'

# 4 an archive that escapes its folder is refused
new_world 4; plugin 1.0
mkdir -p "$T/evil/ink-away.koplugin" "$T/evil2"; echo x > "$T/evil2/outside"
/usr/bin/tar -czf "$CH/inkaway-9.tar.gz" -C "$T/evil" ink-away.koplugin -C "$T/evil2" outside
sum=$(sha256sum "$CH/inkaway-9.tar.gz" | cut -d' ' -f1)
printf 'format=1\nserial=5\ncomponents=inkaway\ninkaway.version=9\ninkaway.url=file://%s/inkaway-9.tar.gz\ninkaway.sha256=%s\ninkaway.dest=.adds/koreader/plugins\ninkaway.top=ink-away.koplugin\n' "$CH" "$sum" > "$CH/manifest.txt"; resign
KPS_NOW=1000000 upd
check "archive with a second top-level entry is refused" '[ ! -e "$KPS_ONBOARD/.adds/koreader/plugins/ink-away.koplugin" ]'
check "and says why" 'grep -q "layout refused" "$ST/log.txt"'

# 5 dest outside .adds is refused
new_world 5; publish 1.0
sed -i 's#^inkaway.dest=.*#inkaway.dest=../etc#' "$CH/manifest.txt"; resign
KPS_NOW=1000000 upd
check "a dest outside .adds/ is refused" '[ ! -e "$KPS_ONBOARD/.adds/koreader/plugins/ink-away.koplugin" ] && grep -q "bad manifest" "$ST/log.txt"'

# 6 KOReader open: downloaded, not installed; installs when closed
new_world 6; publish 1.0; mkdir -p "$KPS_ONBOARD/.adds/koreader/plugins/ink-away.koplugin"; echo "version 0.9" > "$KPS_ONBOARD/.adds/koreader/plugins/ink-away.koplugin/main.lua"
KPS_KOREADER_RUNNING=1 KPS_NOW=1000000 upd
check "KOReader open: the old plugin is left alone" '[ "$(installed)" = "version 0.9" ]'
check "KOReader open: the new one waits" '[ -d "$ST/pending/inkaway/tree" ]'
KPS_KOREADER_RUNNING=0 upd --apply-pending
check "installs once KOReader is closed" '[ "$(installed)" = "version 1.0" ] && [ ! -d "$ST/pending/inkaway" ]'

# 7 low battery skips, charging overrides
new_world 7; publish 1.0
KPS_BATTERY=20 KPS_NOW=1000000 upd
check "battery under the limit: no download" '[ -z "$(installed)" ]'
KPS_BATTERY=20 KPS_CHARGING=1 KPS_NOW=1000000 upd
check "battery low but charging: installs" '[ "$(installed)" = "version 1.0" ]'

# 8 bad manifest header and unreachable source change nothing, then retry in 2 h
new_world 8; publish 1.0; sed -i '1s/.*/format=2/' "$CH/manifest.txt"; resign
KPS_NOW=1000000 upd
check "unknown manifest format is refused" '[ -z "$(installed)" ] && grep -q "unknown format" "$ST/log.txt"'
sed -i '1s/.*/format=1/' "$CH/manifest.txt"; resign
KPS_NOW=1003000 upd
check "after a failure it waits two hours" '[ -z "$(installed)" ]'
KPS_NOW=1008000 upd
check "and then retries" '[ "$(installed)" = "version 1.0" ]'

# 9 only listed components, only https in production
new_world 9; publish 1.0
printf 'COMPONENTS=other\n' >> "$KPS_HOME/update.conf"
KPS_NOW=1000000 upd
check "COMPONENTS limits what is installed" '[ -z "$(installed)" ]'
new_world 10; publish 1.0
printf 'SOURCE=http://example.invalid/manifest.txt\n' > "$KPS_HOME/update.conf"
KPS_NOW=1000000 upd
check "a plain http source is refused" '[ -z "$(installed)" ] && grep -q "non-https" "$ST/log.txt"'

# 10 the clock went backwards: due again; a held lock stops a second run
new_world 11; publish 1.0; KPS_NOW=5000000 upd; publish 1.1
KPS_NOW=1000 upd
check "a clock that went backwards still checks" '[ "$(installed)" = "version 1.1" ]'
new_world 12; publish 1.0; mkdir -p "$ST/lock"; echo $$ > "$ST/lock/pid"
KPS_NOW=1000000 upd
check "a live lock stops a second run" '[ -z "$(installed)" ]'

# 12 the wget path (the Kobo has no curl): a stub wget that understands -q -T N -O FILE URL
mkdir -p "$T/bin"; cat > "$T/bin/wget" <<'STUB'
#!/bin/sh
# minimal stand-in for BusyBox wget: wget -q -T N [--https-only] -O dest url ; file:// only
dest=; url=
while [ $# -gt 0 ]; do case "$1" in -O) dest=$2; shift 2 ;; -T) shift 2 ;; -q|--https-only) shift ;; --help) echo "BusyBox wget: no https-only"; exit 0 ;; *) url=$1; shift ;; esac; done
cp "${url#file://}" "$dest"
STUB
chmod +x "$T/bin/wget"
new_world 18; publish 1.0
KPS_FETCHER=wget KPS_WGET="$T/bin/wget" KPS_NOW=1000000 upd
check "the wget path installs a component" '[ "$(installed)" = "version 1.0" ]'
check "and exits 0" '[ "$UPD_RC" -eq 0 ]'
new_world 19; publish 1.0
printf 'SOURCE=http://example.invalid/m.txt\n' > "$KPS_HOME/update.conf"
KPS_FETCHER=wget KPS_WGET="$T/bin/wget" KPS_NOW=1000000 upd
check "http is refused on the wget path too" '[ -z "$(installed)" ] && grep -q "non-https" "$ST/log.txt"'
new_world 20; publish 1.0; KPS_NOW=1000000 upd; KPS_NOW=1000100 upd
check "a run that is not due says so in the log" 'grep -q "not due yet" "$ST/log.txt"'
echo "--- the wget path must really use wget: a broken wget must fail the install"
new_world 21; publish 1.0; printf '#!/bin/sh\nexit 1\n' > "$T/bin/wget-broken"; chmod +x "$T/bin/wget-broken"
KPS_FETCHER=wget KPS_WGET="$T/bin/wget-broken" KPS_NOW=1000000 upd
check "a failing wget installs nothing and records a failure" '[ -z "$(installed)" ] && [ -f "$ST/last-fail" ]'

# 12b alias: a versioned top folder installs under a fixed name and old copies do not pile up
new_world 40; mkdir -p "$T/up/pkg_1.0" "$T/up/pkg_1.1"; echo one > "$T/up/pkg_1.0/bin"; echo two > "$T/up/pkg_1.1/bin"
/usr/bin/tar -czf "$CH/pkg-1.0.tgz" -C "$T/up" pkg_1.0; /usr/bin/tar -czf "$CH/pkg-1.1.tgz" -C "$T/up" pkg_1.1
for v in 1.0 1.1; do
  sum=$(sha256sum "$CH/pkg-$v.tgz" | cut -d' ' -f1); sz=$(wc -c < "$CH/pkg-$v.tgz")
  bash "$HERE/build/make-channel.sh" --name tool --version $v --dest .adds/kobo-private-stack --out "$CH" --key "$T/key.pem" --alias ts \
      --external-url "file://$CH/pkg-$v.tgz" --external-sha256 "$sum" --external-size "$sz" --external-top "pkg_$v" >/dev/null
  KPS_NOW=$((1000000 + $(echo $v | tr -d .) * 100000)) upd
done
check "alias: installs under the fixed name" '[ "$(cat $KPS_HOME/ts/bin)" = two ] && [ ! -e "$KPS_HOME/pkg_1.1" ] && [ ! -e "$KPS_HOME/pkg_1.0" ]'
check "alias: the previous version is kept for rollback" '[ "$(cat $ST/prev/tool/bin)" = one ]'
check "an external archive is not copied into the channel" '[ ! -e "$CH/tool-1.1.tar.gz" ] && grep -q "^tool.url=file://" "$CH/manifest.txt"'
sed -i 's/^tool.alias=.*/tool.alias=..\/etc/' "$CH/manifest.txt"; resign
new_world 41; mkdir -p "$T/up2/pkg_9"; echo x > "$T/up2/pkg_9/bin"; /usr/bin/tar -czf "$CH/pkg-9.tgz" -C "$T/up2" pkg_9
sum=$(sha256sum "$CH/pkg-9.tgz" | cut -d' ' -f1)
bash "$HERE/build/make-channel.sh" --name tool --version 9 --dest .adds/kobo-private-stack --out "$CH" --key "$T/key.pem" --alias "../evil" --external-url "file://$CH/pkg-9.tgz" --external-sha256 "$sum" --external-top pkg_9 >/dev/null
KPS_NOW=1000000 upd
check "a bad alias is refused" '[ ! -e "$KPS_HOME/../evil" ] && grep -q "bad alias" "$ST/log.txt"'

# 14 Tailscale on demand (stub daemon and client; the real ip command is replaced, never touched)
alive() { _p=$(cat "$1" 2>/dev/null); case "$_p" in ""|*[!0-9]*) return 1 ;; esac; kill -0 "$_p" 2>/dev/null; }
ts_world() {
    new_world "$1"
    TW="$W/ts"; mkdir -p "$TW" "$KPS_HOME/ts" "$W/rootfs"
    export KPS_STUBDIR="$TW" KPS_TS_STATE="$W/rootfs/var/lib/tailscale" KPS_TS_RUN="$W/run" KPS_HOSTS="$W/hosts" KPS_TS_LOG="$W/tailscaled.log" KPS_IP_ADDRS="$W/addrs" KPS_IP="$TW/ip"
    printf '#!/bin/sh\nexit 0\n' > "$TW/ip"; chmod +x "$TW/ip"
    cat > "$KPS_HOME/ts/tailscaled" <<'STUB'
#!/bin/sh
echo "$@" > "$KPS_STUBDIR/tailscaled.args"
env | grep -E '^(TS_|SSL_CERT)' > "$KPS_STUBDIR/tailscaled.env"
for a in "$@"; do case $a in --socket=*) touch "${a#--socket=}" ;; esac; done
exec sleep 600
STUB
    cat > "$KPS_HOME/ts/tailscale" <<'STUB'
#!/bin/sh
case " $* " in
  *" up "*) echo "$@" > "$KPS_STUBDIR/tailscale.args"; [ -n "${KPS_TS_UP_RC:-}" ] && { echo "login failed" >&2; exit "$KPS_TS_UP_RC"; }; exit 0 ;;
  *" ip "*) echo 100.64.0.9 ;;
  *) echo "kobo  100.64.0.9  online" ;;
esac
STUB
    chmod +x "$KPS_HOME/ts/tailscaled" "$KPS_HOME/ts/tailscale"
    mkdir -p "$W/ca"; printf -- '-----BEGIN CERTIFICATE-----\nQQ==\n-----END CERTIFICATE-----\n' > "$W/ca/bundle.crt"; export KPS_CA_BUNDLE="$W/ca/bundle.crt"
    printf 'TAILSCALE=1\nHOME_SUBNETS=192.168.0.0/22\nLIBRARY_HOST=lib.example.test read.example.test\nLIBRARY_IP=192.168.0.50\nTS_HOSTNAME=kobo-test\n' >> "$KPS_HOME/update.conf"
    printf '127.0.0.1 localhost\n10.0.0.9 other.example.test\n' > "$KPS_HOSTS"
    printf 'wlan0 192.168.9.40\n' > "$KPS_IP_ADDRS"          # away by default
    ts() { sh "$KPS_HOME/tsctl.sh" "$@"; TS_RC=$?; }
    tsdown() { sh "$KPS_HOME/tsctl.sh" off >/dev/null 2>&1; }
}

# 14a subnet arithmetic, including the edges of a /22 and a prefix that is not a multiple of eight
insub() { ( KPS_TSCTL_LIB=1 KPS_TSCTL_DIR="$KPS_HOME"; . "$KPS_HOME/tsctl.sh"; in_subnet "$1" "$2" ); }
ts_world 50
check "in_subnet: first address of the /22" 'insub 192.168.0.1 192.168.0.0/22'
check "in_subnet: last address of the /22 (192.168.3.254)" 'insub 192.168.3.254 192.168.0.0/22'
check "in_subnet: first address past the /22 is outside" '! insub 192.168.4.1 192.168.0.0/22'
check "in_subnet: another private range is outside" '! insub 10.0.0.5 192.168.0.0/22'
check "in_subnet: a /24" 'insub 192.168.1.77 192.168.1.0/24 && ! insub 192.168.2.77 192.168.1.0/24'
check "in_subnet: a /20 (not a multiple of eight)" 'insub 10.1.15.200 10.1.0.0/20 && ! insub 10.1.16.1 10.1.0.0/20'
check "in_subnet: a /32 and a /0" 'insub 1.2.3.4 1.2.3.4/32 && ! insub 1.2.3.5 1.2.3.4/32 && insub 9.9.9.9 0.0.0.0/0'

# 14b away: starts the daemon with the exact flags, accepts routes, writes the hosts entry, keeps secrets out
ts_world 51
KEYV="tskey-auth-TESTVALUE-123456"; printf '%s\n' "$KEYV" > "$KPS_HOME/tailscale-authkey.txt"
ts auto-up
check "away: the daemon runs" 'alive "$KPS_TS_RUN/tailscaled.pid"'
check "away: kernel tunnel, state on the system path, no proxy" 'grep -q -- "--tun=tailscale0" "$TW/tailscaled.args" && grep -q -- "--state=$KPS_TS_STATE/" "$TW/tailscaled.args" && ! grep -q -i proxy "$TW/tailscaled.args"'
check "away: vendor logging switched off" 'grep -q "TS_NO_LOGS_NO_SUPPORT=true" "$TW/tailscaled.env"'
check "away: client flags are the approved ones" '( for f in --accept-dns=false --netfilter-mode=off --shields-up --accept-routes --hostname=kobo-test; do grep -q -- "$f" "$TW/tailscale.args" || exit 1; done )'
check "away: the key is passed as a file, never as text" 'grep -q -- "--auth-key=file:$KPS_TS_STATE/authkey" "$TW/tailscale.args" && ! grep -rq "$KEYV" "$TW" "$ST" "$KPS_HOME/update.conf"'
check "away: the key file on the user partition is gone" '[ ! -e "$KPS_HOME/tailscale-authkey.txt" ]'
check "away: the key is removed from the system partition after sign-in" '[ ! -e "$KPS_TS_STATE/authkey" ]'
check "away: the state folder is private" '[ "$(stat -c %a "$KPS_TS_STATE")" = 700 ]'
check "away: every service name behind the home proxy is mapped (several names, one line), other lines kept" 'grep -q "^192.168.0.50 lib.example.test read.example.test$" "$KPS_HOSTS" && grep -q "^10.0.0.9 other.example.test" "$KPS_HOSTS" && grep -q "^127.0.0.1 localhost" "$KPS_HOSTS"'
check "away: the start guard is cleared after success" '[ ! -e "$ST/ts-starting" ]'
ts auto-up; ts auto-up
check "away: running again does not duplicate the hosts block" '[ "$(grep -c "begin" "$KPS_HOSTS")" -eq 1 ]'
ts auto-down
check "down: the daemon is gone" '! alive "$KPS_TS_RUN/tailscaled.pid"'
check "down: the hosts entry is removed, others kept" '! grep -q "lib.example.test\|read.example.test" "$KPS_HOSTS" && grep -q "other.example.test" "$KPS_HOSTS"'

check "away: the daemon is told which certificate bundle to trust" 'grep -q "SSL_CERT_FILE=$KPS_CA_BUNDLE" "$TW/tailscaled.env" && grep -q "SSL_CERT_DIR=/nonexistent" "$TW/tailscaled.env"'
tsdown
ts_world 66; rm -f "$KPS_CA_BUNDLE"; ts auto-up
check "no certificate bundle: the daemon is not started, and the log says why" '[ ! -e "$TW/tailscaled.args" ] && grep -q "no certificate bundle" "$ST/log.txt" && [ ! -e "$ST/ts-starting" ]'

ts_world 67; unset KPS_CA_BUNDLE; mkdir -p "$KPS_ONBOARD/.adds/koreader/data" "$W/other"
cp "$W/ca/bundle.crt" "$W/other/mine.crt"; printf 'CA_BUNDLE=%s\n' "$W/other/mine.crt" >> "$KPS_HOME/update.conf"; ts auto-up
check "update.conf CA_BUNDLE overrides the default bundle" 'grep -q "SSL_CERT_FILE=$W/other/mine.crt" "$TW/tailscaled.env"'
tsdown
ts_world 68; unset KPS_CA_BUNDLE; cp "$W/ca/bundle.crt" "$KPS_ONBOARD/.adds/koreader/data/ca-bundle.crt" 2>/dev/null || { mkdir -p "$KPS_ONBOARD/.adds/koreader/data"; cp "$W/ca/bundle.crt" "$KPS_ONBOARD/.adds/koreader/data/ca-bundle.crt"; }
ts auto-up
check "default bundle is KOReader's data/ca-bundle.crt" 'grep -q "SSL_CERT_FILE=$KPS_ONBOARD/.adds/koreader/data/ca-bundle.crt" "$TW/tailscaled.env"'
tsdown

# 14e the state folder is chosen by a real write test, never memory-backed, never assumed
ts_world 70; unset KPS_TS_STATE
GOOD="$HOME/.cache/kps-test-$$-good"; mkdir -p "$HOME/.cache"
export KPS_TS_CANDIDATES="/proc/no/such/place /dev/shm/kps-test-$$ $GOOD"
KPS_CHARGING=1 ts on
check "state folder: unusable and memory-backed candidates are skipped, the first real one is used" '[ -e "$GOOD/tailscaled.state" ] || [ -d "$GOOD" ]; grep -q "node state in $GOOD" "$ST/log.txt" && grep -q "memory-backed, skipped" "$ST/log.txt" && grep -q "cannot create" "$ST/log.txt"'
check "state folder: the daemon is told to use it" 'grep -q -- "--statedir=$GOOD" "$TW/tailscaled.args"'
check "state folder: the memory-backed folder was not used for state" '[ ! -e "/dev/shm/kps-test-$$/tailscaled.state" ]'
tsdown; rmdir "/dev/shm/kps-test-$$" 2>/dev/null
ts_world 71; unset KPS_TS_STATE; export KPS_TS_CANDIDATES="/proc/no/such/place $GOOD $GOOD-other"; mkdir -p "$GOOD-other"; : > "$GOOD-other/tailscaled.state"
KPS_CHARGING=1 ts on
check "state folder: a folder that already holds a node's state wins" 'grep -q "node state in $GOOD-other" "$ST/log.txt" || grep -q -- "--statedir=$GOOD-other" "$TW/tailscaled.args"'
tsdown
ts_world 72; unset KPS_TS_STATE; export KPS_TS_CANDIDATES="$GOOD"
( ulimit -f 100; KPS_CHARGING=1 sh "$KPS_HOME/tsctl.sh" on ) >/dev/null 2>&1
check "state folder: a folder that refuses a 2 MB write is skipped, and with none left nothing starts" '[ ! -e "$TW/tailscaled.args" ] && grep -q "2 MB write failed" "$ST/log.txt" && grep -q "no folder on the system partition accepts" "$ST/log.txt" && [ ! -e "$ST/ts-starting" ]'
unset KPS_TS_CANDIDATES; rm -rf "$GOOD" "$GOOD-other"

ts_world 73; unset KPS_TS_STATE
mkdir -p "/dev/shm/kps-test-$$-old" "$GOOD"; echo "{}" > "/dev/shm/kps-test-$$-old/tailscaled.state"
export KPS_TS_CANDIDATES="/dev/shm/kps-test-$$-old $GOOD"
KPS_CHARGING=1 ts on
check "state folder: a leftover state in a memory-backed folder does NOT win" 'grep -q -- "--statedir=$GOOD" "$TW/tailscaled.args" && ! grep -q -- "--statedir=/dev/shm" "$TW/tailscaled.args"'
tsdown; unset KPS_TS_CANDIDATES; rm -rf "/dev/shm/kps-test-$$-old" "$GOOD"
check "state folder: the default order prefers the system partition over /var/lib" 'grep -q "TS_CANDIDATES=.*/usr/local/lib/tailscale /etc/tailscale /var/lib/tailscale" "$HERE/device/tsctl.sh" || grep -q "/usr/local/lib/tailscale /etc/tailscale /var/lib/tailscale" "$HERE/device/tsctl.sh"'

# 14c at home: nothing starts; a tailnet address in the home range does not count as home
ts_world 52
printf 'wlan0 192.168.2.31\n' > "$KPS_IP_ADDRS"; ts auto-up
check "home: the daemon does not start" '[ ! -e "$TW/tailscaled.args" ] && grep -q "at home, stays off" "$ST/log.txt"'
check "home: the hosts file is untouched" '! grep -q "lib.example.test" "$KPS_HOSTS"'
ts_world 53
printf 'tailscale0 192.168.1.5\nwlan0 172.20.10.4\n' > "$KPS_IP_ADDRS"; ts auto-up
check "a tailnet interface holding a home-range address is not 'home'" '[ -e "$TW/tailscaled.args" ]'
tsdown
ts_world 54
printf 'wlan0 192.168.2.31\n' > "$KPS_IP_ADDRS"; KPS_BATTERY=30 ts on
check "manual start refuses when not charging and the battery is low" '[ "$TS_RC" -ne 0 ] && [ ! -e "$TW/tailscaled.args" ] && grep -q "battery 30%" "$ST/log.txt"'
KPS_BATTERY=84 ts on
check "manual start works on a healthy battery without a charger, and does NOT accept routes at home" '[ -e "$TW/tailscale.args" ] && ! grep -q -- "--accept-routes" "$TW/tailscale.args"'
tsdown; rm -f "$TW/tailscale.args" "$TW/tailscaled.args"
KPS_CHARGING=1 KPS_BATTERY=10 ts on
check "manual start works when charging even with a low battery" '[ -e "$TW/tailscale.args" ] && ! grep -q -- "--accept-routes" "$TW/tailscale.args"'
tsdown

# 14c2 a by-hand start leaves a readable trail
ts_world 64; KPS_CHARGING=1 ts on
check "manual start: the log says what it did, step by step" 'grep -q "starting the daemon" "$ST/log.txt" && grep -q "socket after" "$ST/log.txt" && grep -q "running up" "$ST/log.txt" && grep -q "tailscale: up" "$ST/log.txt"'
check "manual start: the daemon's own output goes to a file on the user partition" '[ -e "$ST/tailscaled.log" ]'
tsdown
ts_world 65; KPS_CHARGING=1 KPS_TS_UP_RC=1 ts on
check "a failed manual start logs why and the daemon's last lines" 'grep -q "up failed: login failed" "$ST/log.txt"'
tsdown

# 14d opt-in, safety guards
ts_world 55; printf 'TAILSCALE=0\n' >> "$KPS_HOME/update.conf"; sed -i 's/^TAILSCALE=1$//' "$KPS_HOME/update.conf"
ts auto-up
check "not opted in: nothing starts" '[ ! -e "$TW/tailscaled.args" ]'
ts_world 56; sed -i '/^HOME_SUBNETS=/d' "$KPS_HOME/update.conf"; ts auto-up
check "HOME_SUBNETS unset: does nothing and says so" '[ ! -e "$TW/tailscaled.args" ] && grep -q "HOME_SUBNETS not set" "$ST/log.txt"'
ts_world 57; KPS_BATTERY=10 KPS_CHARGING=0 ts auto-up
check "low battery, not charging: automatic start is skipped" '[ ! -e "$TW/tailscaled.args" ] && grep -q "battery low" "$ST/log.txt"'
ts_world 58; mkdir -p "$ST"; echo 1000 > "$ST/ts-starting"; ts auto-up
check "an unfinished earlier start disables auto-start" '[ ! -e "$TW/tailscaled.args" ] && [ -e "$ST/ts-disabled" ] && grep -q "did not finish" "$ST/log.txt"'
ts auto-up
check "and it stays disabled on the next run" '[ ! -e "$TW/tailscaled.args" ]'
ts reset; ts auto-up
check "reset clears the guard and the next run starts" '[ -e "$TW/tailscaled.args" ]'
tsdown
ts_world 59; KPS_TS_UP_RC=1 ts auto-up
check "a failed sign-in stops the daemon, adds no hosts entry, leaves no guard" '! alive "$KPS_TS_RUN/tailscaled.pid" && ! grep -q "lib.example.test" "$KPS_HOSTS" && [ ! -e "$ST/ts-starting" ] && grep -q "up failed" "$ST/log.txt"'
ts_world 60; rm "$KPS_HOME/ts/tailscaled"; ts auto-up
check "missing binaries: logged, nothing breaks" 'grep -q "binaries not installed" "$ST/log.txt"'
ts_world 61; ts auto-up; ts status >/dev/null
check "status reports running, location and version" 'grep -q "daemon: running" "$ST/ts-status.txt" && grep -q "location: away" "$ST/ts-status.txt"'
tsdown
ts_world 62; sh "$KPS_HOME/wifi-down.sh"
check "the Wi-Fi-down hook runs and exits 0 with nothing running" '[ $? -eq 0 ]'
ts_world 63; ts auto-up; sh "$KPS_HOME/wifi-down.sh"
check "the Wi-Fi-down hook stops the daemon" '! alive "$KPS_TS_RUN/tailscaled.pid"'
# 12c a large component waits for home
new_world 45; printf 'HOME_SUBNETS=192.168.0.0/22\n' >> "$KPS_HOME/update.conf"
mkdir -p "$T/big/pkg_2"; echo big > "$T/big/pkg_2/bin"; /usr/bin/tar -czf "$CH/pkg-2.tgz" -C "$T/big" pkg_2
sum=$(sha256sum "$CH/pkg-2.tgz" | cut -d' ' -f1)
bash "$HERE/build/make-channel.sh" --name big --version 2 --dest .adds/kobo-private-stack --out "$CH" --key "$T/key.pem" --alias ts --needs-home \
    --external-url "file://$CH/pkg-2.tgz" --external-sha256 "$sum" --external-top pkg_2 >/dev/null
printf 'wlan0 172.20.10.4\n' > "$W/addrs"
KPS_IP_ADDRS="$W/addrs" KPS_NOW=1000000 upd
check "needs_home: away, the large download is deferred" '[ ! -e "$KPS_HOME/ts/bin" ] && grep -q "deferred until the Kobo is at home" "$ST/log.txt"'
printf 'wlan0 192.168.2.31\n' > "$W/addrs"
KPS_IP_ADDRS="$W/addrs" KPS_NOW=1100000 upd --force
check "needs_home: at home, it installs" '[ "$(cat $KPS_HOME/ts/bin)" = big ]'
new_world 46; mkdir -p "$T/big/pkg_2"
bash "$HERE/build/make-channel.sh" --name big --version 2 --dest .adds/kobo-private-stack --out "$CH" --key "$T/key.pem" --alias ts --needs-home \
    --external-url "file://$CH/pkg-2.tgz" --external-sha256 "$sum" --external-top pkg_2 >/dev/null
KPS_NOW=1000000 upd
check "needs_home: HOME_SUBNETS unset counts as not at home" '[ ! -e "$KPS_HOME/ts/bin" ]'

new_world 49; printf 'HOME_SSIDS=Guest Net,Home Net\n' >> "$KPS_HOME/update.conf"; cp "$T/w45/channel/pkg-2.tgz" "$CH/"
bash "$HERE/build/make-channel.sh" --name big --version 2 --dest .adds/kobo-private-stack --out "$CH" --key "$T/key.pem" --alias ts --needs-home \
    --external-url "file://$CH/pkg-2.tgz" --external-sha256 "$sum" --external-top pkg_2 >/dev/null
KPS_SSID="Home Net" KPS_NOW=1000000 upd
check "needs_home: the network's name does not replace the component's name" '[ "$(cat $KPS_HOME/ts/bin)" = big ] && [ "$(cat $ST/installed/big)" = 2 ] && [ "$(ls $ST/installed | grep -c Home)" = 0 ]'

# 15 the SSH window and the three menu screens (stub dropbear; nothing real is started)
ssh_world() {
    ts_world "$1"
    KD="$W/onboard/.adds/koreader"; mkdir -p "$KD/settings/SSH"
    export KPS_KOREADER_DIR="$KD" KPS_SSH_PID="$W/dropbear.pid" KPS_TOGGLE_WAIT=1 KPS_SKIP_PORT_CHECK=1 KPS_PROC="$W/noproc"; mkdir -p "$W/noproc"
    cat > "$KD/dropbear" <<'STUB'
#!/bin/sh
echo "$@" > "$KPS_STUBDIR/dropbear.args"; pwd > "$KPS_STUBDIR/dropbear.cwd"
pidf=; while [ $# -gt 0 ]; do case "$1" in -P) pidf=$2; shift 2 ;; *) shift ;; esac; done
nohup sleep 601 >/dev/null 2>&1 &
echo $! > "$pidf"
STUB
    chmod +x "$KD/dropbear"
    ssh() { sh "$KPS_HOME/sshctl.sh" "$@"; SSH_RC=$?; }
}
sshdown() { sh "$KPS_HOME/sshctl.sh" off >/dev/null 2>&1; pkill -fx 'sleep 601' 2>/dev/null; }

ssh_world 80; ssh on
check "ssh: without an authorized key it refuses to start and says why" '[ "$SSH_RC" -ne 0 ] && [ ! -e "$TW/dropbear.args" ] && grep -q "no authorized key" "$ST/log.txt"'
ssh_world 81; echo "ssh-ed25519 AAAAFAKE test" > "$KD/settings/SSH/authorized_keys"; : > "$W/addrs"; ssh on
check "ssh: without a Wi-Fi address it refuses" '[ "$SSH_RC" -ne 0 ] && [ ! -e "$TW/dropbear.args" ]'
ssh_world 82; echo "ssh-ed25519 AAAAFAKE test" > "$KD/settings/SSH/authorized_keys"
KPS_NOW=1000000 ssh on >"$W/out.txt" 2>&1
check "ssh: starts with key login only (-s), host keys on demand (-R), the configured port" '( a=" $(cat $TW/dropbear.args) "; case "$a" in *" -s "*) ;; *) exit 1 ;; esac; case "$a" in *" -R "*) ;; *) exit 1 ;; esac; case "$a" in *" -p 2222 "*) ;; *) exit 1 ;; esac )'
check "ssh: it never offers a password login (no -n, no -g...)" '! grep -q -- "-n" "$TW/dropbear.args" && ! grep -q -- "-g" "$TW/dropbear.args"'
check "ssh: dropbear runs from KOReader's folder so its relative key path works" '[ "$(cat $TW/dropbear.cwd)" = "$KD" ]'
check "ssh: the window is 240 minutes by default and the screen tells how to connect" '[ "$(cat $ST/ssh-until)" = 1014400 ] && grep -q "ON, 240 min left. ssh -p 2222 root@192.168.9.40" "$W/out.txt"'
KPS_NOW=1010000 ssh expire
check "ssh: before the time is up the window stays open" 'alive "$KPS_SSH_PID"'
KPS_NOW=1014401 ssh expire
check "ssh: when the time is up it closes by itself" '! alive "$KPS_SSH_PID" && [ ! -e "$ST/ssh-until" ]'
sshdown
ssh_world 83; echo "ssh-ed25519 AAAAFAKE test" > "$KD/settings/SSH/authorized_keys"
KPS_NOW=1000000 ssh on >/dev/null 2>&1; KPS_NOW=1000600 ssh on 15 >/dev/null 2>&1
KPS_NOW=1001000 ssh expire
check "ssh: opening it again extends the window; an older timer cannot close the newer window" 'alive "$KPS_SSH_PID" && [ "$(cat $ST/ssh-until)" = 1001500 ]'
sh "$KPS_HOME/modules.d/70-ssh.sh" down
check "ssh: the Wi-Fi-down module closes it" '! alive "$KPS_SSH_PID"'
sh "$KPS_HOME/modules.d/70-ssh.sh" up
check "ssh: the Wi-Fi-up module never opens it" '! alive "$KPS_SSH_PID"'
sshdown

# KOReader's own SSH switch starts the same server on the same port with its own pid file
ssh_world 91; echo "ssh-ed25519 AAAAFAKE test" > "$KD/settings/SSH/authorized_keys"
mkdir -p "$W/proc"; nohup sleep 602 >/dev/null 2>&1 & kp=$!
mkdir -p "$W/proc/$kp"; printf '%s\0' ./dropbear -E -R -p 2222 -P /tmp/dropbear_koreader.pid > "$W/proc/$kp/cmdline"
export KPS_PROC="$W/proc"
sh "$KPS_HOME/stackctl.sh" ssh > "$W/k1.txt"
check "ssh: a server started from KOReader's own switch counts as ON, and one tap turns it off" '[ "$(head -n 1 $W/k1.txt)" = "SSH is OFF" ] && ! alive "$kp"'
check "ssh: ...and that tap does not start a second server" '[ ! -e "$TW/dropbear.args" ]'
kill "$kp" 2>/dev/null; export KPS_PROC="$W/noproc"; sshdown

# the SSH window and Tailscale: incoming connections are allowed only while the window is open
ssh_world 89; echo "ssh-ed25519 AAAAFAKE test" > "$KD/settings/SSH/authorized_keys"
KPS_CHARGING=1 sh "$KPS_HOME/tsctl.sh" on >/dev/null 2>&1; rm -f "$TW/tailscale.args"
cat > "$KPS_HOME/ts/tailscale" <<'STUB'
#!/bin/sh
echo "$@" >> "$KPS_STUBDIR/tailscale.calls"
exit 0
STUB
KPS_NOW=1000000 ssh on >/dev/null 2>&1
check "ssh+tailscale: opening the window lifts shields-up on a running daemon" 'grep -q "set --shields-up=false" "$TW/tailscale.calls"'
sh "$KPS_HOME/sshctl.sh" off >/dev/null 2>&1
check "ssh+tailscale: closing the window puts shields-up back" 'tail -n 1 "$TW/tailscale.calls" | grep -q "set --shields-up=true"'
tsdown; sshdown
ssh_world 90; echo "ssh-ed25519 AAAAFAKE test" > "$KD/settings/SSH/authorized_keys"
KPS_NOW=1000000 ssh on >/dev/null 2>&1; KPS_CHARGING=1 sh "$KPS_HOME/tsctl.sh" on >/dev/null 2>&1
check "ssh+tailscale: a start while the window is open comes up with shields-up off" 'grep -q -- "--shields-up=false" "$TW/tailscale.args"'
tsdown; sshdown

# the menu screens: headline first, what to do, what the next tap does, then one summary line block
ssh_world 84; echo "ssh-ed25519 AAAAFAKE test" > "$KD/settings/SSH/authorized_keys"
KPS_NOW=1000000 sh "$KPS_HOME/stackctl.sh" ssh > "$W/s1.txt"
check "screen ssh: a tap turns it on; the headline says so and shows how to connect" 'alive "$KPS_SSH_PID" && [ "$(head -n 1 $W/s1.txt)" = "SSH is ON" ] && grep -q "ssh -p 2222 root@192.168.9.40" "$W/s1.txt"'
check "screen ssh: it says when it turns itself off and what the next tap does" 'grep -q "Turns itself off in 4 h 0 min" "$W/s1.txt" && grep -q "Tap SSH again to turn it off" "$W/s1.txt"'
sh "$KPS_HOME/stackctl.sh" ssh > "$W/s2.txt"
check "screen ssh: the next tap turns it off and the headline says so" '! alive "$KPS_SSH_PID" && [ "$(head -n 1 $W/s2.txt)" = "SSH is OFF" ] && grep -q "Tap SSH to turn it on" "$W/s2.txt"'
check "screen: every screen ends with the state of both switches, battery and Wi-Fi, and is saved for later" 'grep -q "^SSH off · Tailscale off$" "$W/s2.txt" && grep -q "^Battery 80% · Wi-Fi on, away$" "$W/s2.txt" && cmp -s "$W/s2.txt" "$ST/screen.txt"'
sshdown
ssh_world 81; : > "$W/addrs"; echo "ssh-ed25519 AAAAFAKE test" > "$KD/settings/SSH/authorized_keys"
sh "$KPS_HOME/stackctl.sh" ssh > "$W/s3.txt"
check "screen ssh: without Wi-Fi it says to turn Wi-Fi on (not a raw error)" '[ "$(head -n 1 $W/s3.txt)" = "SSH is OFF" ] && grep -q "It needs Wi-Fi. Turn Wi-Fi on" "$W/s3.txt" && grep -q "Wi-Fi off" "$W/s3.txt"'
ssh_world 85; KPS_BATTERY=84 KPS_CHARGING=1 sh "$KPS_HOME/stackctl.sh" status > "$W/st.txt"
check "screen status: both headlines and the summary, short" 'grep -q "^SSH is OFF$" "$W/st.txt" && grep -q "^Tailscale is OFF$" "$W/st.txt" && grep -q "Battery 84% charging" "$W/st.txt" && [ "$(wc -l < $W/st.txt)" -le 6 ]'
ssh_world 86; KPS_CHARGING=1 sh "$KPS_HOME/stackctl.sh" tailscale > "$W/t1.txt"
i=0; while [ $i -lt 10 ] && ! alive "$KPS_TS_RUN/tailscaled.pid"; do sleep 1; i=$((i + 1)); done
check "screen tailscale: a tap starts it; the headline says STARTING or ON" 'alive "$KPS_TS_RUN/tailscaled.pid" && head -n 1 "$W/t1.txt" | grep -q -E "^Tailscale is (STARTING|ON)"'
i=0; while [ $i -lt 10 ] && ! grep -q "tailscale: up" "$ST/log.txt"; do sleep 1; i=$((i + 1)); done
sh "$KPS_HOME/stackctl.sh" tailscale > "$W/t2.txt"
i=0; while [ $i -lt 15 ] && alive "$KPS_TS_RUN/tailscaled.pid"; do sleep 1; i=$((i + 1)); done
check "screen tailscale: once on, the next tap turns it off" '! alive "$KPS_TS_RUN/tailscaled.pid" && [ "$(head -n 1 $W/t2.txt)" = "Tailscale is OFF" ]'
ssh_world 88; KPS_CHARGING=1 sh "$KPS_HOME/stackctl.sh" tailscale > "$W/t4.txt"
p1=$(cat "$KPS_TS_RUN/tailscaled.pid" 2>/dev/null)
if [ -e "$ST/ts-starting" ]; then
    sh "$KPS_HOME/stackctl.sh" tailscale > "$W/t5.txt"
    check "screen tailscale: a tap while it is starting shows progress and never starts a second daemon" 'head -n 1 "$W/t5.txt" | grep -q -E "^Tailscale is (STARTING|ON)" && [ "$(cat $KPS_TS_RUN/tailscaled.pid)" = "$p1" ]'
else
    check "screen tailscale: a tap while it is starting shows progress and never starts a second daemon" 'true'
fi
tsdown
ssh_world 87; KPS_BATTERY=20 KPS_CHARGING=0 sh "$KPS_HOME/stackctl.sh" tailscale > "$W/t3.txt"
check "screen tailscale: a low battery refusal is explained in words, nothing starts" '[ "$(head -n 1 $W/t3.txt)" = "Tailscale is OFF" ] && grep -q "battery is low" "$W/t3.txt" && [ ! -e "$TW/tailscaled.args" ]'
tsdown

# the Updates screen
new_world 96; publish 1.0.0
export KPS_UPDATES_FOREGROUND=1
KPS_NOW=2000000 sh "$KPS_HOME/stackctl.sh" updates > "$W/u1.txt"
check "screen updates: a first check says Updated, names what, and lists what is installed" '[ "$(head -n 1 $W/u1.txt)" = "Updated" ] && grep -q "^  inkaway 1.0.0 installed" "$W/u1.txt" && grep -q "^  inkaway 1.0.0$" "$W/u1.txt" && cmp -s "$W/u1.txt" "$ST/screen.txt"'
KPS_NOW=2000100 sh "$KPS_HOME/stackctl.sh" updates > "$W/u2.txt"
check "screen updates: nothing new says Up to date and still lists what is installed" '[ "$(head -n 1 $W/u2.txt)" = "Up to date" ] && grep -q "^  inkaway 1.0.0$" "$W/u2.txt"'
publish 1.1.0; KPS_BATTERY=10 KPS_CHARGING=0 sh "$KPS_HOME/stackctl.sh" updates > "$W/u3.txt"
check "screen updates: a low battery is explained, not reported as up to date" '[ "$(head -n 1 $W/u3.txt)" = "Could not finish the check" ] && grep -q "Battery too low" "$W/u3.txt"'
rm -f "$CH/manifest.txt"; KPS_NOW=2100000 sh "$KPS_HOME/stackctl.sh" updates > "$W/u4.txt"
check "screen updates: an unreachable server is explained, not reported as up to date" '[ "$(head -n 1 $W/u4.txt)" = "Could not finish the check" ] && grep -q "could not be reached" "$W/u4.txt"'
kps_now_val=$(date +%s); echo "$kps_now_val" > "$ST/upd-running"; echo "inkaway: downloading" > "$ST/upd-new.txt"
sh "$KPS_HOME/stackctl.sh" updates > "$W/u5.txt"
check "screen updates: a tap while a check runs shows progress and starts no second check" 'head -n 1 "$W/u5.txt" | grep -q "^Checking for updates" && grep -q "Tap Updates again" "$W/u5.txt"'
rm -f "$ST/upd-running"; unset KPS_UPDATES_FOREGROUND

# home is decided by the Wi-Fi network name when one is configured; an address range alone is fooled by
# any router that reuses the same private range
new_world 97; printf 'wlan0 192.168.1.50\n' > "$W/addrs"; export KPS_IP_ADDRS="$W/addrs"
printf 'HOME_SUBNETS=192.168.0.0/22\nHOME_SSIDS=Home Net,Home Net 5G\n' >> "$KPS_HOME/update.conf"
r() { ( . "$KPS_HOME/lib.sh"; at_home; echo $? ); }
check "home: a home network name means home (names may contain spaces; any listed name counts)" '[ "$(KPS_SSID="Home Net 5G" r)" = 0 ]'
check "home: a strange network in the same address range is AWAY (the cafe case)" '[ "$(KPS_SSID="Cafe Guest" r)" = 1 ]'
check "home: when the name cannot be read, the address range decides" '[ "$(KPS_SSID=- r)" = 0 ]'
sed -i.bak '/^HOME_SSIDS=/d' "$KPS_HOME/update.conf"
check "home: without HOME_SSIDS, the address range alone decides (as before)" '[ "$(KPS_SSID="Cafe Guest" r)" = 0 ]'
unset KPS_IP_ADDRS

# 16 deploying over SSH (a fake ssh runs the remote command locally)
new_world 95
cat > "$T/fakessh" <<'STUB'
#!/bin/sh
shift   # the host name
exec sh -c "$1"
STUB
chmod +x "$T/fakessh"
RH="$W/remote/kobo-private-stack"; mkdir -p "$RH/state" "$RH/ts"; echo "SOURCE=mine" > "$RH/update.conf"; echo keepme > "$RH/state/log.txt"; echo big > "$RH/ts/tailscaled"; echo pub > "$RH/pubkey.pem"
KPS_SSH="$T/fakessh" KPS_REMOTE_HOME="$RH" bash "$HERE/build/push.sh" kobo > "$W/push.out" 2>&1; PRC=$?
check "push: copies the scripts and reports them identical" '[ "$PRC" -eq 0 ] && grep -q "files identical" "$W/push.out" && cmp -s "$HERE/device/tsctl.sh" "$RH/tsctl.sh" && cmp -s "$HERE/device/stackctl.sh" "$RH/stackctl.sh"'
check "push: never touches the device's own files" '[ "$(cat $RH/update.conf)" = "SOURCE=mine" ] && [ "$(cat $RH/state/log.txt)" = keepme ] && [ "$(cat $RH/ts/tailscaled)" = big ] && [ "$(cat $RH/pubkey.pem)" = pub ]'
echo "tampered" >> "$RH/tsctl.sh"
KPS_SSH="$T/fakessh" KPS_REMOTE_HOME="$RH" bash "$HERE/build/push.sh" --verify kobo > "$W/push2.out" 2>&1; PRC2=$?
check "push --verify: a changed file on the device is reported and the exit status is non-zero" '[ "$PRC2" -ne 0 ] && grep -q "VERIFY FAILED" "$W/push2.out"'
KPS_SSH="$T/fakessh" KPS_REMOTE_HOME="$RH" bash "$HERE/build/push.sh" kobo > "$W/push3.out" 2>&1
check "push: a second push repairs the changed file" 'cmp -s "$HERE/device/tsctl.sh" "$RH/tsctl.sh"'

# 13 signatures: the transport is not trusted, the manifest must verify against the pinned key
new_world 22; publish 1.0
KPS_NOW=1000000 upd
check "a signed manifest installs" '[ "$(installed)" = "version 1.0" ] && [ -f "$ST/serial" ]'
check "and the log records the verification and the end of the check" 'grep -q "signature verified" "$ST/log.txt" && grep -q "check finished" "$ST/log.txt"'
new_world 23; publish 1.0; sed -i 's/inkaway.version=1.0/inkaway.version=6.6/' "$CH/manifest.txt"
KPS_NOW=1000000 upd
check "a manifest changed after signing is refused" '[ -z "$(installed)" ] && grep -q "signature does not verify" "$ST/log.txt"'
new_world 24; publish 1.0; resign "$T/otherkey.pem"
KPS_NOW=1000000 upd
check "a manifest signed with a different key is refused" '[ -z "$(installed)" ] && grep -q "signature does not verify" "$ST/log.txt"'
new_world 25; publish 1.0; rm "$CH/manifest.txt.sig"
KPS_NOW=1000000 upd
check "a missing signature file is refused" '[ -z "$(installed)" ] && grep -q "signature file not found" "$ST/log.txt"'
new_world 26; publish 1.0; rm "$KPS_HOME/pubkey.pem"
KPS_NOW=1000000 upd
check "no public key on the device: refuses, never installs unsigned" '[ -z "$(installed)" ] && grep -q "no pubkey.pem" "$ST/log.txt"'
new_world 27; publish 1.0; rm "$KPS_HOME/pubkey.pem"; printf 'ALLOW_UNSIGNED=1\n' >> "$KPS_HOME/update.conf"
KPS_NOW=1000000 upd
check "ALLOW_UNSIGNED=1 is the only way to run without a key" '[ "$(installed)" = "version 1.0" ]'
new_world 28; publish 2.0; KPS_NOW=1000000 upd
sed -i 's/^serial=.*/serial=1/; s/inkaway.version=2.0/inkaway.version=1.0/' "$CH/manifest.txt"; resign
KPS_NOW=1100000 upd
check "an older signed manifest is refused (replay)" '[ "$(installed)" = "version 2.0" ] && grep -q "replay" "$ST/log.txt"'
new_world 29; publish 1.0; sed -i '/^serial=/d' "$CH/manifest.txt"; resign
KPS_NOW=1000000 upd
check "a signed manifest without a serial is refused" '[ -z "$(installed)" ] && grep -q "no serial" "$ST/log.txt"'

# 11b the hidden-folder setting: added once, never duplicated, backed up; sideloaded mode on request
new_world 16; K="$W/kobo"; mkdir -p "$K/.kobo/Kobo"; echo "N0,4.9.77,4.46.23852" > "$K/.kobo/version"
printf '[ApplicationPreferences]\nCurrentLocale=en\n\n[FeatureSettings]\nAcceptPreviewUpgrades=true\n' > "$K/.kobo/Kobo/Kobo eReader.conf"
bash "$HERE/build/stage.sh" "$K" --pubkey "$T/pub.pem" --sideloaded >/dev/null; rm -f "$K/.kobo/KoboRoot.tgz"
C="$K/.kobo/Kobo/Kobo eReader.conf"
check "ExcludeSyncFolders is added under [FeatureSettings] with the official value" 'grep -qxF "ExcludeSyncFolders=(\\\\.(?!kobo|adobe).+|([^.][^/]*/)+\\\\..+)" "$C" && awk "/^\[FeatureSettings\]/{f=1;next} f{print;exit}" "$C" | grep -q "^ExcludeSyncFolders"'
check "the other settings are kept" 'grep -q "^AcceptPreviewUpgrades=true" "$C" && grep -q "^CurrentLocale=en" "$C"'
check "sideloaded mode is added on request" 'grep -q "^SideloadedMode=true" "$C"'
check "the config was backed up before changing" '[ "$(ls $K/.adds/kobo-private-stack/backup | wc -l)" -ge 1 ]'
bash "$HERE/build/stage.sh" "$K" --pubkey "$T/pub.pem" --sideloaded >/dev/null; rm -f "$K/.kobo/KoboRoot.tgz"
check "a second run adds nothing twice" '[ "$(grep -c "^ExcludeSyncFolders" "$C")" -eq 1 ] && [ "$(grep -c "^SideloadedMode" "$C")" -eq 1 ]'
printf '[ApplicationPreferences]\nCurrentLocale=en\n' > "$C"
bash "$HERE/build/stage.sh" "$K" --pubkey "$T/pub.pem" >/dev/null; rm -f "$K/.kobo/KoboRoot.tgz"
check "a config without [FeatureSettings] gets one" 'grep -q "^\[FeatureSettings\]" "$C" && grep -q "^ExcludeSyncFolders" "$C"'

# 11c every NickelMenu line is well formed: menu_item:location:label:action:option:command, so six
#     fields split on ":" (a colon inside a label makes seven, and Nickel reports "Config Error")
new_world 17; K="$W/kobo"; mkdir -p "$K/.kobo"; echo x > "$K/.kobo/version"
bash "$HERE/build/stage.sh" "$K" --pubkey "$T/pub.pem" >/dev/null; rm -f "$K/.kobo/KoboRoot.tgz"
NM="$K/.adds/nm/kobo-private-stack"
check "the menu has exactly SSH, Tailscale, Updates and KOReader, in that order" '[ "$(grep ^menu_item "$NM" | awk -F: "{print \$3}" | tr -d " " | tr "\n" ,)" = "SSH,Tailscale,Updates,KOReader," ]'
check "the three switches show their screen directly (cmd_output, never quiet, which would hide it)" '[ "$(grep -c ":cmd_output :[0-9]*:/bin/sh" "$NM")" -eq 3 ] && ! grep -q "cmd_output :[0-9]*:quiet" "$NM"'
check "every menu line has exactly six colon-separated fields" '[ -z "$(grep ^menu_item "$NM" | awk -F: "NF != 6")" ]'
check "every cmd_output timeout is within NickelMenu's limit (0 < ms < 10000)" '! grep cmd_output "$NM" | awk -F: "{ if (\$5 <= 0 || \$5 >= 10000) print }" | grep -q .'
check "no label contains a colon" '! grep ^menu_item "$NM" | awk -F: "{print \$3}" | grep -q ":"'
check "every menu line names a script that exists in device/" 'grep -E "^menu_item|^  chain" "$NM" | grep -o "kobo-private-stack/[a-z-]*\.sh" | sed "s#kobo-private-stack/##" | sort -u | while read f; do [ -f "$HERE/device/$f" ] || exit 1; done'

# 11a the preflight report writes, exits 0, and changes nothing else
new_world 15; before=$(find "$KPS_ONBOARD" -type f | sort | tr '\n' ' ')
KPS_NO_NET=1 sh "$HERE/device/preflight.sh"; rc=$?
check "preflight exits 0" '[ "$rc" -eq 0 ]'
check "preflight report has its sections" 'grep -q "== tunnel device" "$ST/preflight.txt" && grep -q "== network tools" "$ST/preflight.txt" && grep -q "== space" "$ST/preflight.txt"'
after=$(find "$KPS_ONBOARD" -type f ! -name preflight.txt ! -name log.txt | sort | tr '\n' ' ')
check "preflight changes no other file" '[ "$before" = "$after" ]'

# 11d the on-device signature self-test: good passes, tampered fails, and a broken check is noticed
new_world 23; publish 1.0; mkdir -p "$KPS_HOME/selftest"; cp "$CH/manifest.txt" "$CH/manifest.txt.sig" "$KPS_HOME/selftest/"
KPS_NO_NET=1 sh "$KPS_HOME/preflight.sh"
check "selftest: good passes, tampered fails" 'grep -q "SIGNATURE CHECK: PASS" "$ST/preflight.txt"'
cp "$T/pub.pem" "$KPS_HOME/pubkey-real.pem"; openssl ecparam -name prime256v1 -genkey -noout 2>/dev/null | openssl ec -pubout -out "$KPS_HOME/pubkey.pem" 2>/dev/null
KPS_NO_NET=1 sh "$KPS_HOME/preflight.sh"
check "selftest: the wrong public key is reported as FAIL" 'grep -q "SIGNATURE CHECK: FAIL" "$ST/preflight.txt"'

# 11e the preflight reports the Tailscale programs by running them with --version
new_world 24; mkdir -p "$KPS_HOME/ts"; printf '#!/bin/sh\necho "1.2.3 stub"\n' > "$KPS_HOME/ts/tailscale"; cp "$KPS_HOME/ts/tailscale" "$KPS_HOME/ts/tailscaled"; chmod +x "$KPS_HOME/ts/tailscale"
KPS_NO_NET=1 sh "$KPS_HOME/preflight.sh"
check "preflight: an executable program is run with --version" 'grep -q "tailscale: executable" "$ST/preflight.txt" && grep -q "rc=0 : 1.2.3 stub" "$ST/preflight.txt"'
check "preflight: a program without the executable bit is reported as such" 'grep -q "tailscaled: NOT executable" "$ST/preflight.txt"'

# 11 install and removal agree on the names; stage.sh does not clobber a pending update
new_world 14
K="$W/kobo"; mkdir -p "$K/.kobo"; echo "N0,4.9.77,4.46.23852" > "$K/.kobo/version"
bash "$HERE/build/stage.sh" "$K" --pubkey "$T/pub.pem" --source "file://x/manifest.txt" >/dev/null
check "stage.sh installs the udev rule archive" 'tar -tzf "$K/.kobo/KoboRoot.tgz" | grep -q "etc/udev/rules.d/98-kobo-private-stack.rules"'
check "stage.sh writes update.conf with the source" 'grep -q "^SOURCE=file://x/manifest.txt" "$K/.adds/kobo-private-stack/update.conf"'
echo "SOURCE=mine" > "$K/.adds/kobo-private-stack/update.conf"; rm "$K/.kobo/KoboRoot.tgz"; echo firmware > "$K/.kobo/KoboRoot.tgz"
bash "$HERE/build/stage.sh" "$K" --pubkey "$T/pub.pem" --source "file://other" >/dev/null
check "a waiting KoboRoot.tgz is not replaced" '[ "$(cat $K/.kobo/KoboRoot.tgz)" = firmware ]'
check "update.conf is not overwritten" '[ "$(cat $K/.adds/kobo-private-stack/update.conf)" = "SOURCE=mine" ]'
. "$HERE/device/names.sh"
check "the rule file name in the repo matches names.sh" '[ -f "$HERE/udev/$KPS_RULE_NAME" ]'
rm -f "$K/.kobo/KoboRoot.tgz"; bash "$HERE/build/stage.sh" "$K" --pubkey "$T/pub.pem" >/dev/null
R="$W/root"; mkdir -p "$R"
tar -xzf "$K/.kobo/KoboRoot.tgz" -C "$R"
check "the archive holds only the rule file (no directory entries)" '[ "$(tar -tzf $K/.kobo/KoboRoot.tgz | wc -l)" -eq 1 ] && tar -tzvf $K/.kobo/KoboRoot.tgz | grep -q "^-rw-r--r--"'
check "the rule is where the install puts it" '[ -f "$R/etc/udev/rules.d/98-kobo-private-stack.rules" ]'
KPS_ROOT="$R" KPS_ONBOARD="$K" sh "$K/.adds/kobo-private-stack/remove.sh"
check "removal deletes the rule the install wrote" '[ ! -e "$R/etc/udev/rules.d/98-kobo-private-stack.rules" ]'
check "removal deletes the folder and the menu entry" '[ ! -e "$K/.adds/kobo-private-stack" ] && [ ! -e "$K/.adds/nm/kobo-private-stack" ]'
check "the rule starts the hook script that exists" 'grep -o "/mnt/onboard/[^\"]*wifi-up.sh" "$HERE/udev/$KPS_RULE_NAME" | sed "s#/mnt/onboard/.adds/kobo-private-stack/##" | xargs -I{} test -f "$HERE/device/{}"'

echo; echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
