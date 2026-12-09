#!/bin/sh
# Start KOReader, first installing any update that was downloaded while it was open.
# NickelMenu starts KOReader through this.
DIR=$(cd "$(dirname "$0")" && pwd)
/bin/sh "$DIR/update.sh" --apply-pending >/dev/null 2>&1
exec /bin/sh "${KPS_KOREADER:-/mnt/onboard/.adds/koreader/koreader.sh}"
