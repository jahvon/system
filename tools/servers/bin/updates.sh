#!/bin/sh
# Reports a server's pending OS updates and anything stopping them, read-only. Exits 1 when it needs attention.
#   usage: updates.sh <server>
set -eu
SERVERS_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
. "$SERVERS_DIR/lib/registry.sh"

name=$(reg_require_server "${1:-}")
raw=$(ssh -o BatchMode=yes -o ConnectTimeout=8 "$name" 'sh -s' < "$SERVERS_DIR/lib/updates-probe.sh") \
    || { echo "$name: unreachable over SSH" >&2; exit 1; }
printf '%s\n' "$raw" | sed 's/=/: /' | sed "s/^/$name /"

get() { printf '%s\n' "$raw" | sed -n "s/^$1=//p"; }
warn=0
flag() { echo "[WARN] $1"; warn=1; }
[ -z "$(get foreign_suites)" ] || flag "sources list other releases ($(get foreign_suites)); a release upgrade likely stopped halfway. Restore the *.distUpgrade backups before upgrading"
[ -z "$(get leftover_files)" ] || flag "leftover upgrade files in sources.list.d: $(get leftover_files)"
[ -z "$(get disabled_sources)" ] || flag "disabled sources get no updates: $(get disabled_sources)"
[ "$(get lists_age_days)" -le 2 ] 2>/dev/null || flag "package lists are $(get lists_age_days) days old; apt update isn't running"
[ "$(get unattended)" = 1 ] || flag "unattended security upgrades are off"
[ "$(get pending_security)" = 0 ] || flag "$(get pending_security) security updates pending"
[ "$(get reboot_required)" = no ] || flag "reboot required for: $(get reboot_packages)"
[ "$(get kernel_running)" = "$(get kernel_newest)" ] || flag "running kernel $(get kernel_running), newest installed $(get kernel_newest)"
[ "$warn" = 0 ] && echo "[OK] $name is up to date"
exit "$warn"
