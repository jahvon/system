#!/bin/sh
# Updates Mochi on a server to the latest release with Mochi's own updater, which verifies the checksum.
#   usage: mochi-upgrade.sh <server>
set -eu
SERVERS_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
. "$SERVERS_DIR/lib/registry.sh"

name=$(reg_require_server "${1:-}")

ssh -o BatchMode=yes -o ConnectTimeout=8 "$name" sh -s <<'EOF'
set -eu
mochi="$HOME/.mochi/bin/mochi"
if [ ! -x "$mochi" ]; then
    echo "$(hostname): Mochi is not installed; install it from https://docs.mochiexec.io/getting-started/installation" >&2
    exit 3
fi
before=$("$mochi" --version | awk '{ print $NF }')
"$mochi" cli update >/dev/null
echo "$(hostname): mochi $before -> $("$mochi" --version | awk '{ print $NF }')"
EOF
