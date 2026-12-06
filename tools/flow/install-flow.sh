#!/bin/sh
# Installs the flow CLI into ~/.local/bin (no sudo) after verifying the release checksum.
#   usage: install-flow.sh            # latest release
#          FLOW_VERSION=2.5.2 install-flow.sh
# Also run on servers over ssh (`sh -s`), so it must stay self-contained.
set -eu

dest="${FLOW_INSTALL_DIR:-$HOME/.local/bin}"
version="${FLOW_VERSION:-}"
version="${version#v}"
if [ -z "$version" ]; then
    version=$(curl -fsSL https://api.github.com/repos/flowexec/flow/releases/latest \
        | sed -n 's/.*"tag_name": *"v\{0,1\}\([^"]*\)".*/\1/p')
    [ -n "$version" ] || { echo "could not resolve the latest flow release" >&2; exit 1; }
fi

current=$("$dest/flow" --version 2>/dev/null | awk '/^Version/ { print $2 }' || true)
if [ "$current" = "$version" ]; then
    echo "$(hostname): already on flow $current in $dest"
    exit 0
fi

os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in
    x86_64 | amd64) arch=amd64 ;;
    aarch64 | arm64) arch=arm64 ;;
    *) echo "unsupported architecture: $(uname -m)" >&2; exit 2 ;;
esac
if command -v sha256sum >/dev/null 2>&1; then sha="sha256sum"; else sha="shasum -a 256"; fi

tarball="flow_v${version}_${os}_${arch}.tar.gz"
base="https://github.com/flowexec/flow/releases/download/v${version}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fsSL -o "$tmp/$tarball" "$base/$tarball"
curl -fsSL -o "$tmp/sums" "$base/flow_${version}_checksums.txt"
(cd "$tmp" && grep -F "  $tarball" sums | $sha -c - >/dev/null) || { echo "checksum mismatch for $tarball" >&2; exit 1; }
tar -xzf "$tmp/$tarball" -C "$tmp" flow
[ "$("$tmp/flow" --version 2>/dev/null | awk '/^Version/ { print $2 }')" = "$version" ] \
    || { echo "downloaded binary is not flow $version" >&2; exit 1; }

mkdir -p "$dest"
# Rename into place so a running flow keeps its old inode.
cp "$tmp/flow" "$dest/.flow.new" && chmod 755 "$dest/.flow.new" && mv -f "$dest/.flow.new" "$dest/flow"
echo "$(hostname): flow ${current:-none} -> $version in $dest"

# Older installs put flow in /usr/local/bin. Point it at this copy so PATHs without ~/.local/bin
# (GUI apps, launchd, systemd) run the same version.
old=/usr/local/bin/flow
if [ -e "$old" ] && [ "$(readlink "$old" 2>/dev/null)" != "$dest/flow" ]; then
    if [ -w /usr/local/bin ] && [ -O "$old" ]; then
        ln -sf "$dest/flow" "$old" && echo "$(hostname): $old now links to $dest/flow"
    else
        echo "$(hostname): $old is an older root-owned copy; replace it once with: sudo ln -sf $dest/flow $old"
    fi
fi
