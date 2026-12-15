#!/bin/sh
# Release a GitHub Action from the current repo: create vX.Y.Z on the target ref, then move vX to it.
#   VERSION   X.Y.Z or vX.Y.Z; default is the patch after the latest release
#   REF       commit-ish to release; default origin/main
#   DRY_RUN   true to print the plan without changing anything
set -eu

git rev-parse --is-inside-work-tree > /dev/null
repo=$(gh repo view --json nameWithOwner -q .nameWithOwner)
git fetch -q --tags --force origin
sha=$(git rev-parse "${REF:-origin/main}^{commit}")

version=${VERSION:-}
if [ -z "$version" ]; then
  latest=$(gh release list -R "$repo" --exclude-drafts --exclude-pre-releases -L 1 --json tagName -q '.[0].tagName')
  [ -n "$latest" ] || { echo "[ERROR] No release yet; pass --version" >&2; exit 1; }
  if [ "$(git rev-parse "refs/tags/$latest^{commit}")" = "$sha" ]; then
    echo "[ERROR] Nothing new since $latest; pass --version=$latest to only move the major tag" >&2
    exit 1
  fi
  version=$(echo "${latest#v}" | awk -F. '{ printf "%d.%d.%d", $1, $2, $3 + 1 }')
fi
version="v${version#v}"
major=${version%%.*}

echo "Repo:    $repo"
echo "Release: $version at $(git log -1 --format='%h %s' "$sha")"
echo "Move:    $major -> $version"

if current=$(git rev-parse -q --verify "refs/tags/$major^{commit}") && ! git merge-base --is-ancestor "$current" "$sha"; then
  echo "[ERROR] $major is at $(git rev-parse --short "$current"), which is not behind this commit; refusing to move it backwards" >&2
  exit 1
fi

release_exists=false
if existing=$(git rev-parse -q --verify "refs/tags/$version^{commit}"); then
  [ "$existing" = "$sha" ] || { echo "[ERROR] $version already exists at ${existing%"${existing#???????}"}, not this commit" >&2; exit 1; }
  release_exists=true
  echo "         $version already released here; only moving $major"
fi

if [ "${DRY_RUN:-false}" = "true" ]; then
  echo "[DRY RUN] Nothing changed"
  exit 0
fi

if [ "$release_exists" = false ]; then
  gh release create "$version" -R "$repo" --target "$sha" --title "$version" --generate-notes --latest
fi

git tag -fa "$major" -m "Update $major tag" "$sha"
git push --force origin "refs/tags/$major"

remote=$(git ls-remote origin "refs/tags/$major^{}" | cut -f1)
[ "$remote" = "$sha" ] || { echo "[ERROR] $major on origin is $remote, expected $sha" >&2; exit 1; }
echo "[DONE] $version released; $major now points at it"
