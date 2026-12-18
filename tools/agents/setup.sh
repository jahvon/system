#!/usr/bin/env bash
# Install the agent coordinator's systemd user units. The timer is enabled only with ENABLE=true,
# which also turns off the old Saturday dependabot sweeps; DISABLE=true reverses both. Linux only.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
units="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
[ "$(uname -s)" = Linux ] || { echo "systemd units are Linux only" >&2; exit 1; }
mkdir -p "$units"
sed "s|@COORDINATOR@|$here/coordinator.sh|" "$here/systemd/agent-coordinator.service" > "$units/agent-coordinator.service"
cp "$here/systemd/agent-coordinator.timer" "$units/agent-coordinator.timer"
systemctl --user daemon-reload
# The coordinator takes over the hand-installed Saturday dependabot sweeps, so exactly one of them runs
old_sweeps=()
for t in dependabot-sweep-flow.timer dependabot-sweep-mochi.timer; do
  [ -f "$units/$t" ] && old_sweeps+=("$t")
done
if [ "${DISABLE:-false}" = true ]; then
  systemctl --user disable --now agent-coordinator.timer
  [ "${#old_sweeps[@]}" -eq 0 ] || systemctl --user enable --now "${old_sweeps[@]}"
elif [ "${ENABLE:-false}" = true ]; then
  [ "${#old_sweeps[@]}" -eq 0 ] || systemctl --user disable --now "${old_sweeps[@]}"
  systemctl --user enable --now agent-coordinator.timer
fi
[ "${#old_sweeps[@]}" -eq 0 ] || echo "old dependabot sweeps: $(systemctl --user is-enabled "${old_sweeps[@]}" | paste -sd' ' -)"
echo "installed units in $units; timer $(systemctl --user is-enabled agent-coordinator.timer 2> /dev/null || echo disabled)"
