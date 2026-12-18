#!/bin/sh
# git:ship's cancelled-run handling against a throwaway local remote and a stubbed gh (no network).
# Expect: rerun-then-green exit 0 with 1 re-run; newer-run-going exit 0 with 0; cancelled-again exit 3 with 1.
set -u
ship="$(cd "$(dirname "$0")/.." && pwd)/ship.sh"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
git init -q --bare "$T/origin.git"
git init -q -b main "$T/repo"
cd "$T/repo" || exit 1
git commit -q --allow-empty -m init
git remote add origin "$T/origin.git"
git push -q origin main
git switch -q -c feat
git commit -q --allow-empty -m "feat: x"
SHA=$(git rev-parse HEAD)
export T SHA
cat > "$T/bin/gh" << 'STUB'
#!/bin/sh
case "$*" in
  *nameWithOwner*) echo x/y ;;
  *defaultBranchRef*) echo main ;;
  "pr list"*"--state open"*) echo 7 ;;
  *"--json author"*) echo me ;;
  "api user"*) echo me ;;
  *"--json url"*) echo https://github.com/x/y/pull/7 ;;
  *actions/workflows*) echo 1 ;;
  *headRefOid,statusCheckRollup*)
    n=$(cat "$T/n" 2> /dev/null || echo 0)
    echo $((n + 1)) > "$T/n"
    echo "$SHA"
    line=$(sed -n "$((n + 1))p" "$T/script")
    [ -n "$line" ] || line=$(tail -n 1 "$T/script")
    echo "$line" ;;
  "run list"*"--branch"*) cat "$T/newer" ;;
  "run list"*"--commit"*) echo 0 ;;
  "run rerun"*) echo rerun >> "$T/reruns" ;;
esac
STUB
printf '#!/bin/sh\n' > "$T/bin/sleep"
chmod +x "$T/bin/gh" "$T/bin/sleep"

url=https://github.com/x/y/actions/runs/100/job/1
failed=0
check() { # check <name> <newer runs going> <expected exit> <expected re-runs> <rollup per poll...>
  name=$1 newer=$2 want_code=$3 want_reruns=$4
  shift 4
  rm -f "$T/n" "$T/reruns"
  echo "$newer" > "$T/newer"
  printf '%s\n' "$@" | sed "s|\$| build $url|" > "$T/script"
  (cd "$T/repo" && PATH="$T/bin:$PATH" TIMEOUT=5 sh "$ship" > /dev/null 2>&1)
  code=$?
  reruns=$(wc -l < "$T/reruns" 2> /dev/null || echo 0)
  if [ "$code" = "$want_code" ] && [ "$reruns" -eq "$want_reruns" ]; then
    echo "[PASS] $name"
  else
    echo "[FAIL] $name: exit $code (want $want_code), re-runs $reruns (want $want_reruns)"
    failed=1
  fi
}
check rerun-then-green 0 0 1 cancel pending pass
check newer-run-going 1 0 0 cancel cancel pass
check cancelled-again 0 3 1 cancel pending cancel
exit $failed
