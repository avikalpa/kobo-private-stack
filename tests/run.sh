#!/bin/sh
# Sandbox tests for the updater. Run under the shell the Kobo has:
#   busybox ash tests/run.sh      (and plain sh)
# No device, no network: manifests and archives are file:// URLs.
set -u
# the BUILDER runs on a computer (GNU tar, bash); the DEVICE scripts under test run in the shell you choose
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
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
check "the menu file has entries" '[ "$(grep -c ^menu_item "$NM")" -ge 4 ]'
check "every menu line has exactly six colon-separated fields" '[ -z "$(grep ^menu_item "$NM" | awk -F: "NF != 6")" ]'
check "no label contains a colon" '! grep ^menu_item "$NM" | awk -F: "{print \$3}" | grep -q ":"'
check "every menu line names a script that exists in device/" 'grep ^menu_item "$NM" | grep -o "kobo-private-stack/[a-z-]*\.sh" | sed "s#kobo-private-stack/##" | sort -u | while read f; do [ -f "$HERE/device/$f" ] || exit 1; done'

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
