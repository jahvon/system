#!/bin/sh
# Installs tools at the versions the mise configs pin, and links their binaries into /usr/local/bin
# so they run for any user without mise or a repo's own mise.toml getting involved.
#   usage: install-tools.sh TOOL...
set -eu
for tool in "$@"; do
    mise install "$tool"
    for dir in $(mise bin-paths "$tool"); do
        for bin in "$dir"/*; do
            [ -x "$bin" ] && [ ! -d "$bin" ] && ln -sf "$bin" "/usr/local/bin/${bin##*/}"
        done
    done
done
# Downloads would otherwise stay in the image layer.
rm -rf "${MISE_CACHE_DIR:-/tmp/mise-cache}"
