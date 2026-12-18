#!/usr/bin/env bash
# Install the agent coordinator's systemd user units. The timer is enabled only with ENABLE=true;
# DISABLE=true stops and disables it. Linux only.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
units="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
[ "$(uname -s)" = Linux ] || { echo "systemd units are Linux only" >&2; exit 1; }
mkdir -p "$units"
sed "s|@COORDINATOR@|$here/coordinator.sh|" "$here/systemd/agent-coordinator.service" > "$units/agent-coordinator.service"
cp "$here/systemd/agent-coordinator.timer" "$units/agent-coordinator.timer"
systemctl --user daemon-reload
if [ "${DISABLE:-false}" = true ]; then
  systemctl --user disable --now agent-coordinator.timer
elif [ "${ENABLE:-false}" = true ]; then
  systemctl --user enable --now agent-coordinator.timer
fi
echo "installed units in $units; timer $(systemctl --user is-enabled agent-coordinator.timer 2> /dev/null || echo disabled)"
