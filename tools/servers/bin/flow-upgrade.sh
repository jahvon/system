#!/bin/sh
# Installs this machine's flow version on a server, in ~/.local/bin after verifying the release checksum.
#   usage: flow-upgrade.sh <server>
set -eu
SERVERS_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
. "$SERVERS_DIR/lib/registry.sh"

name=$(reg_require_server "${1:-}")
version=$(flow --version 2>/dev/null | awk '/^Version/ { print $2 }')
[ -n "$version" ] || { echo "could not read this machine's flow version" >&2; exit 1; }

ssh -o BatchMode=yes -o ConnectTimeout=8 "$name" "FLOW_VERSION=$version sh -s" < "$SERVERS_DIR/../flow/install-flow.sh"
