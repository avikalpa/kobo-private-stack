#!/bin/bash
# Deploy the device scripts to a Kobo over SSH, so no USB cable is needed. Open the window first on the Kobo:
# NickelMenu > "SSH" (four hours by default, key login only).
#
#   build/push.sh [HOST]            copy device/ and verify every file by SHA-256   (HOST default: kobo)
#   build/push.sh --verify [HOST]   only compare checksums
#
# It never touches the device's own files: update.conf, pubkey.pem, state/, ts/ and selftest/.
# Changing the udev rules or the menu still needs stage.sh (a KoboRoot.tgz install is a USB job).
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
VERIFY=0; HOST=kobo
for a in "$@"; do case "$a" in --verify) VERIFY=1 ;; *) HOST=$a ;; esac; done
SSHC=${KPS_SSH:-ssh}
REMOTE=${KPS_REMOTE_HOME:-/mnt/onboard/.adds/kobo-private-stack}

list() { ( cd "$HERE/device" && find . -type f ! -name update.conf ! -name pubkey.pem ! -path './state/*' ! -path './ts/*' ! -path './selftest/*' | sort ); }

if [ "$VERIFY" = 0 ]; then
    tar -C "$HERE/device" --exclude=./update.conf --exclude=./pubkey.pem --exclude=./state --exclude=./ts --exclude=./selftest -cf - . \
        | $SSHC "$HOST" "mkdir -p '$REMOTE' && tar -C '$REMOTE' -xf -"
fi
# the device checks its own files against our checksums
( cd "$HERE/device" && list | xargs sha256sum ) | $SSHC "$HOST" "cd '$REMOTE' && sha256sum -c -" > /tmp/push-verify.$$ 2>&1 || { cat /tmp/push-verify.$$; rm -f /tmp/push-verify.$$; echo "VERIFY FAILED on $HOST" >&2; exit 1; }
n=$(grep -c ': OK' /tmp/push-verify.$$ || true); rm -f /tmp/push-verify.$$
echo "$HOST: $n files identical to this repository"
