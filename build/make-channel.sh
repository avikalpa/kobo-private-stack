#!/bin/sh
# Build one component of the update channel on a computer (not on the Kobo).
#
#   build/make-channel.sh --name inkaway --version 4.7.0-cwng.1 \
#       --src /path/to/ink-away.koplugin --dest .adds/koreader/plugins \
#       --url-base https://example.org/channel --out channel --needs-koreader-stopped
#
# Writes OUT/NAME-VERSION.tar.gz and (re)writes that component's lines in
# OUT/manifest.txt. The archive is reproducible: sorted names, fixed times and owners.
set -eu
name=; version=; src=; dest=; base=; out=; stop=0
while [ $# -gt 0 ]; do
    case "$1" in
        --name) name=$2; shift 2 ;;
        --version) version=$2; shift 2 ;;
        --src) src=$2; shift 2 ;;
        --dest) dest=$2; shift 2 ;;
        --url-base) base=$2; shift 2 ;;
        --out) out=$2; shift 2 ;;
        --needs-koreader-stopped) stop=1; shift ;;
        *) echo "unknown option $1" >&2; exit 2 ;;
    esac
done
for v in name version src dest base out; do
    eval "[ -n \"\${$v}\" ]" || { echo "missing --$v" >&2; exit 2; }
done
[ -d "$src" ] || { echo "no such folder: $src" >&2; exit 1; }
top=$(basename "$src")
mkdir -p "$out"
tgz="$out/$name-$version.tar.gz"
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime='2000-01-01 00:00Z' \
    -C "$(dirname "$src")" -czf "$tgz" "$top"
sum=$(sha256sum "$tgz" | cut -d' ' -f1)
size=$(wc -c < "$tgz")

m="$out/manifest.txt"
if [ -f "$m" ]; then grep -v "^$name\\." "$m" | grep -v '^components=' | grep -v '^format=' > "$m.tmp" || true; else : > "$m.tmp"; fi
comps=$( (grep -o '^[a-z0-9_-]*\.version=' "$m.tmp" | sed 's/\.version=//'; echo "$name") | sort -u | tr '\n' ' ' | sed 's/ $//')
{
    echo "format=1"
    echo "components=$comps"
    cat "$m.tmp"
    echo "$name.version=$version"
    echo "$name.url=$base/$name-$version.tar.gz"
    echo "$name.sha256=$sum"
    echo "$name.size=$size"
    echo "$name.dest=$dest"
    echo "$name.top=$top"
    [ "$stop" = 1 ] && echo "$name.needs_koreader_stopped=1"
} > "$m"
rm -f "$m.tmp"
echo "built $tgz ($size bytes, sha256 $sum)"
