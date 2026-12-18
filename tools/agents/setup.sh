#!/usr/bin/env bash
# Install the coordinator's systemd user units, one timer entry per `schedule` time in
# coordinator.yaml. The timer is enabled only with ENABLE=true; DISABLE=true turns it off. Linux only.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
units="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
[ "$(uname -s)" = Linux ] || { echo "systemd units are Linux only" >&2; exit 1; }
mkdir -p "$units"
cp "$here/systemd/agent-coordinator.service" "$units/agent-coordinator.service"
{
  printf '[Unit]\nDescription=Agent coordinator passes (times from coordinator.yaml)\n\n[Timer]\n'
  yq -r '.schedule[]' "$here/coordinator.yaml" | while read -r t; do
    [[ $t =~ ^[0-2][0-9]:[0-5][0-9]$ ]] || { echo "bad schedule time '$t' (want HH:MM)" >&2; exit 1; }
    printf 'OnCalendar=*-*-* %s:00 America/New_York\n' "$t"
  done
  printf 'Persistent=false\nUnit=agent-coordinator.service\n\n[Install]\nWantedBy=timers.target\n'
} > "$units/agent-coordinator.timer"
systemctl --user daemon-reload
if [ "${DISABLE:-false}" = true ]; then
  systemctl --user disable --now agent-coordinator.timer
elif [ "${ENABLE:-false}" = true ]; then
  systemctl --user enable --now agent-coordinator.timer
fi
echo "timer $(systemctl --user is-enabled agent-coordinator.timer 2> /dev/null || echo disabled):" \
  "$(yq -r '.schedule | join(", ")' "$here/coordinator.yaml") ET"
