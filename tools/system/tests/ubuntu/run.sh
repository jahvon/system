#!/bin/sh
# Bootstrap a throwaway Ubuntu container from this checkout and check the resulting shell.
set -e
root=$(git rev-parse --show-toplevel)
runtime=${CONTAINER_RUNTIME:-docker}
image=system/bootstrap-test:ubuntu-24.04

"$runtime" build -q -t "$image" "$root/tools/system/tests/ubuntu" > /dev/null

# Ship the working tree, uncommitted changes included, as a fresh repo at the path bootstrap.sh uses.
cd "$root"
git ls-files -z --cached --others --exclude-standard \
  | xargs -0 sh -c 'for f; do [ -f "$f" ] && printf "%s\0" "$f"; done' sh \
  | tar --null -T - -cf - \
  | "$runtime" run --rm -i \
      -e GIT_USER_NAME=bootstrap-test -e GIT_USER_EMAIL=bootstrap-test@example.invalid -e GITHUB_USER=bootstrap-test \
      -e BOOTSTRAP_TARGET=ubuntu-server \
      "$image" bash -c '
        set -e
        repo=$HOME/workspaces/github.com/jahvon/system
        mkdir -p "$repo" && tar -xf - -C "$repo" && cd "$repo"
        git init -q && git add -A && git -c user.name=t -c user.email=t@example.invalid commit -qm snapshot
        sh tools/bootstrap.sh
        zsh -l -c "
          set -e
          cd $repo
          flow check system:shell
          node -v && pnpm --version && go version && ruby -v
        "
        echo "[PASS] ubuntu bootstrap"
      '
