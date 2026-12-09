#!/bin/bash
# Make the key pair that signs a channel. The PRIVATE key stays on your computer, never in a
# repository and never on the Kobo; the PUBLIC key goes to the Kobo (stage.sh copies it) and
# makes it refuse any manifest that was not signed with the private one.
#
#   build/keygen.sh [DIR]        default DIR: ~/.config/kobo-private-stack
#
# ECDSA P-256 with SHA-256: the Kobo's old OpenSSL (1.0.1) can verify it; it cannot do Ed25519.
set -euo pipefail
D=${1:-$HOME/.config/kobo-private-stack}
mkdir -p "$D"; chmod 700 "$D"
if [ -e "$D/channel-signing.pem" ]; then echo "key already exists: $D/channel-signing.pem (not replaced)"; exit 0; fi
umask 077
openssl ecparam -name prime256v1 -genkey -noout -out "$D/channel-signing.pem"
openssl ec -in "$D/channel-signing.pem" -pubout -out "$D/channel-signing.pub.pem" 2>/dev/null
chmod 600 "$D/channel-signing.pem"; chmod 644 "$D/channel-signing.pub.pem"
echo "private key: $D/channel-signing.pem (keep it; back it up privately)"
echo "public key:  $D/channel-signing.pub.pem"
