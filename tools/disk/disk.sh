#!/usr/bin/env bash
# Keep disk usage in check: reclaim rebuildable caches, warn before the disk fills, and schedule both.
#
#   disk.sh clean    # dry run unless APPLY=true
#   disk.sh check    # notify when free space is under MIN_FREE_PCT
#   disk.sh setup    # macOS: install the hourly check and weekly clean as launchd agents
#
# check runs without flow: flow cannot start once the disk is full, because it writes a log first.
set -euo pipefail

APPLY="${APPLY:-false}"
MIN_FREE_PCT="${MIN_FREE_PCT:-15}"
DOCKER_KEEP="${DOCKER_KEEP:-336h}"
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$DIR/../.." && pwd)"
LOGS="$HOME/Library/Logs/disk-maintenance"
LABEL=dev.jahvon.system.disk

log() { printf '%s\n' "$*" >&2; }
dry() { [ "$APPLY" != "true" ]; }
has() { command -v "$1" > /dev/null; }
size() { du -sh "$1" 2> /dev/null | cut -f1; }
free_line() { df -h "$HOME" | awk 'NR==2 {print $4 " free of " $2 " (" $5 " used)"}'; }
step() { if dry; then log "  [dry-run] $*"; else log "  $*"; fi; }

cmd_clean() {
  log "$(date '+%F %T') disk: $(free_line)"
  dry && log "dry run: nothing will change (rerun with apply=true)"

  if has go; then
    step "go build cache: $(size "$(go env GOCACHE)")"
    dry || go clean -cache
  fi
  if has brew; then
    step "homebrew: old versions and downloads"
    dry || brew cleanup -s --prune=all > /dev/null 2>&1
  fi
  if has uv; then
    step "uv cache: unused entries of $(size "$(uv cache dir)")"
    dry || uv cache prune > /dev/null
  fi
  if has docker && docker info > /dev/null 2>&1; then
    step "docker: images unused by any container and older than $DOCKER_KEEP"
    dry || docker image prune -a -f --filter "until=$DOCKER_KEEP" | tail -1 >&2
  fi
  # Colima's VM disk only grows on the host until the guest trims its free blocks.
  if has colima && colima status > /dev/null 2>&1; then
    step "colima VM disk: $(size "$HOME/.colima/_lima/_disks"), trim free blocks"
    dry || colima ssh -- sudo fstrim -a > /dev/null
  fi

  log "worktrees:"
  APPLY="$APPLY" "$REPO/dev/worktrees.sh" clean

  log "$(date '+%F %T') disk: $(free_line)"
}

cmd_check() {
  local free_pct
  free_pct="$(df -Pk "$HOME" | awk 'NR==2 {printf "%d", $4 * 100 / $2}')"
  if [ "$free_pct" -ge "$MIN_FREE_PCT" ]; then
    echo "ok: ${free_pct}% free"
    return
  fi
  local msg
  msg="Only ${free_pct}% free ($(df -h "$HOME" | awk 'NR==2 {print $4}')). Run: flow clean system/disk -- --apply=true"
  log "$(date '+%F %T') low: $msg"
  if has osascript; then
    osascript -e "display notification \"$msg\" with title \"Disk space low\" sound name \"Basso\""
  fi
}

plist() {
  local name="$1" shell="$2" flag="$3" schedule="$4" command="$5"
  cat << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL-$name</string>
  <key>ProgramArguments</key>
  <array><string>/bin/$shell</string><string>$flag</string><string>$command</string></array>
  $schedule
  <key>StandardOutPath</key><string>$LOGS/$name.log</string>
  <key>StandardErrorPath</key><string>$LOGS/$name.log</string>
</dict>
</plist>
EOF
}

cmd_setup() {
  [[ "$OSTYPE" == darwin* ]] || { echo "[SKIP] disk agents are macOS-only"; exit 0; }
  local agents="$HOME/Library/LaunchAgents" domain name
  domain="gui/$(id -u)"
  mkdir -p "$agents" "$LOGS"

  plist check bash -c "<key>StartInterval</key><integer>3600</integer><key>RunAtLoad</key><true/>" \
    "MIN_FREE_PCT=$MIN_FREE_PCT '$DIR/disk.sh' check" > "$agents/$LABEL-check.plist"
  # Monday 10:00 local, outside quiet hours. clean needs a login shell for mise and Homebrew on PATH;
  # check doesn't, so it still runs when a full disk breaks shell startup.
  plist clean zsh -lc "<key>StartCalendarInterval</key><dict><key>Weekday</key><integer>1</integer><key>Hour</key><integer>10</integer><key>Minute</key><integer>0</integer></dict>" \
    "APPLY=true '$DIR/disk.sh' clean" > "$agents/$LABEL-clean.plist"

  for name in check clean; do
    plutil -lint -s "$agents/$LABEL-$name.plist"
    launchctl bootout "$domain/$LABEL-$name" 2> /dev/null || true
    launchctl bootstrap "$domain" "$agents/$LABEL-$name.plist"
  done
  echo "[DONE] hourly check (warns under ${MIN_FREE_PCT}% free) and Monday 10:00 clean; logs in ${LOGS/#$HOME/~}"
}

case "${1:-}" in
  clean) cmd_clean ;;
  check) cmd_check ;;
  setup) cmd_setup ;;
  *) log "usage: disk.sh clean|check|setup"; exit 2 ;;
esac
