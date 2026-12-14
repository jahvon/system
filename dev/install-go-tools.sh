#!/bin/sh

# f:verb=install f:name=tools
# f:desc=Install Go developer tools (gopls, dlv, mockgen, linters, codegen); Go itself comes from mise

set -e

if ! command -v go > /dev/null; then
  echo "go is not on PATH; run 'flow install dotfiles:mise' first"
  exit 1
fi
echo "Using $(go version)"

# Project-pinned tools (ginkgo, golangci-lint) stay out: repos pin those themselves or via Homebrew.
for pkg in \
  golang.org/x/tools/gopls \
  github.com/go-delve/delve/cmd/dlv \
  go.uber.org/mock/mockgen \
  honnef.co/go/tools/cmd/staticcheck \
  golang.org/x/vuln/cmd/govulncheck \
  github.com/google/yamlfmt/cmd/yamlfmt \
  github.com/spf13/cobra-cli \
  github.com/oapi-codegen/oapi-codegen/v2/cmd/oapi-codegen \
  github.com/atombender/go-jsonschema \
  github.com/google/ko
do
  echo "Installing ${pkg##*/}..."
  go install "$pkg@latest"
done

echo "[DONE] Go tools installed to $(go env GOPATH)/bin"
