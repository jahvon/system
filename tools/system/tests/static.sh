#!/bin/sh
# Fast checks for the system repo; needs flow, mise and ruby on PATH.
set -u
cd "$(git rev-parse --show-toplevel)"
failed=0
fail() { echo "[FAIL] $1"; failed=1; }

echo "== flowfiles"
# shellcheck disable=SC2046
flow schema validate $(git ls-files --cached --others --exclude-standard '*.flow') || fail "flowfile schema"

echo "== shell scripts"
for f in $(git ls-files --cached --others --exclude-standard '*.sh'); do
  [ -f "$f" ] || continue
  case "$(head -n 1 "$f")" in
    *bash*) bash -n "$f" || fail "$f" ;;
    *zsh*) zsh -n "$f" || fail "$f" ;;
    *) sh -n "$f" || fail "$f" ;;
  esac
done

echo "== Brewfile"
ruby -c tools/packages/Brewfile > /dev/null || fail "Brewfile does not parse"

echo "== mise.toml"
mise config get --file tools/dotfiles/templates/mise.toml tools > /dev/null || fail "mise.toml does not parse"

[ "$failed" -eq 0 ] && echo "[PASS] static checks" || exit 1
