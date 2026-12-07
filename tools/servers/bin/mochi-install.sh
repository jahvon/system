#!/bin/sh
# Installs the Mochi CLI (no desktop app, no license) on a server with Mochi's installer, which verifies checksums.
# The installer adds ~/.mochi/bin to the login shell's rc file if it isn't there. Add a license later with `mochi license set`.
#   usage: mochi-install.sh <server>
set -eu
SERVERS_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
. "$SERVERS_DIR/lib/registry.sh"

name=$(reg_require_server "${1:-}")

ssh -o BatchMode=yes -o ConnectTimeout=8 "$name" sh -s <<'EOF'
set -eu
if [ -x "$HOME/.mochi/bin/mochi" ]; then
    echo "$(hostname): Mochi $("$HOME/.mochi/bin/mochi" --version | awk '{ print $NF }') is already installed; use update server:mochi"
    exit 0
fi
curl -fsSL https://install.mochiexec.io \
    | MOCHI_SKIP_DESKTOP=1 bash >/dev/null
echo "$(hostname): installed $("$HOME/.mochi/bin/mochi" --version)"
EOF
