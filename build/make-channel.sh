#!/bin/sh
# Build one component of the update channel on a computer (not on the Kobo).
#
#   build/make-channel.sh --name inkaway --version 4.7.0-cwng.1 \
#       --src /path/to/ink-away.koplugin --dest .adds/koreader/plugins \
#       --url-base https://example.org/channel --out channel --key ~/.config/kobo-private-stack/channel-signing.pem \
#       --needs-koreader-stopped
#
# Writes OUT/NAME-VERSION.tar.gz and (re)writes that component's lines in
# OUT/manifest.txt. The archive is reproducible: sorted names, fixed times and owners.
set -eu
name=; version=; src=; dest=; base=; out=; stop=0; key=; alias=; home=0; xurl=; xsum=; xsize=; xtop=
while [ $# -gt 0 ]; do
    case "$1" in
        --name) name=$2; shift 2 ;;
        --version) version=$2; shift 2 ;;
        --src) src=$2; shift 2 ;;
        --dest) dest=$2; shift 2 ;;
        --url-base) base=$2; shift 2 ;;
        --out) out=$2; shift 2 ;;
        --key) key=$2; shift 2 ;;
        --alias) alias=$2; shift 2 ;;
        --needs-home) home=1; shift ;;
        --external-url) xurl=$2; shift 2 ;;
        --external-sha256) xsum=$2; shift 2 ;;
        --external-size) xsize=$2; shift 2 ;;
        --external-top) xtop=$2; shift 2 ;;
        --needs-koreader-stopped) stop=1; shift ;;
        *) echo "unknown option $1" >&2; exit 2 ;;
    esac
done
if [ -n "$xurl" ]; then src=external; base=external; fi
for v in name version src dest base out key; do
    eval "[ -n \"\${$v}\" ]" || { echo "missing --$v" >&2; exit 2; }
done
[ -r "$key" ] || { echo "cannot read the signing key $key" >&2; exit 1; }
mkdir -p "$out"
if [ -n "$xurl" ]; then
    # an archive somebody else publishes (for example the vendor's own download): only the manifest
    # lines are written, pinned to the checksum given here, which the signature then vouches for
    [ -n "$xsum" ] && [ -n "$xtop" ] || { echo "--external-url needs --external-sha256 and --external-top" >&2; exit 2; }
    top=$xtop; sum=$xsum; size=$xsize; tgz=$xurl
else
    [ -d "$src" ] || { echo "no such folder: $src" >&2; exit 1; }
    top=$(basename "$src")
    tgz="$out/$name-$version.tar.gz"
    tar --sort=name --owner=0 --group=0 --numeric-owner --mtime='2000-01-01 00:00Z' \
        -C "$(dirname "$src")" -czf "$tgz" "$top"
    sum=$(sha256sum "$tgz" | cut -d' ' -f1)
    size=$(wc -c < "$tgz")
fi

m="$out/manifest.txt"
if [ -f "$m" ]; then grep -v "^$name\\." "$m" | grep -v '^components=' | grep -v '^format=' | grep -v '^serial=' > "$m.tmp" || true; else : > "$m.tmp"; fi
comps=$( (grep -o '^[a-z0-9_-]*\.version=' "$m.tmp" | sed 's/\.version=//'; echo "$name") | sort -u | tr '\n' ' ' | sed 's/ $//')
{
    echo "format=1"
    echo "serial=$(date +%s)"       # rises with every build: the Kobo refuses an older signed manifest
    echo "components=$comps"
    cat "$m.tmp"
    echo "$name.version=$version"
    if [ -n "$xurl" ]; then echo "$name.url=$xurl"; else echo "$name.url=$base/$name-$version.tar.gz"; fi
    echo "$name.sha256=$sum"
    [ -n "$size" ] && echo "$name.size=$size"
    echo "$name.dest=$dest"
    echo "$name.top=$top"
    [ -n "$alias" ] && echo "$name.alias=$alias"
    [ "$home" = 1 ] && echo "$name.needs_home=1"
    [ "$stop" = 1 ] && echo "$name.needs_koreader_stopped=1"
} > "$m"
rm -f "$m.tmp"
openssl dgst -sha256 -sign "$key" -out "$m.sig" "$m"
openssl dgst -sha256 -verify <(openssl ec -in "$key" -pubout 2>/dev/null) -signature "$m.sig" "$m" >/dev/null || { echo "signature self-check failed" >&2; exit 1; }
echo "signed $m.sig"
echo "built $tgz ($size bytes, sha256 $sum)"
