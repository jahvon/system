#!/bin/sh
# Runs on a server through `ssh <server> sh -s`. Prints key=value lines about OS updates and changes nothing.
codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
src=/etc/apt/sources.list.d
echo "release=$(. /etc/os-release && echo "$PRETTY_NAME")"

# Suites in enabled Ubuntu sources that aren't this release (a release upgrade that stopped halfway leaves these).
foreign=$(awk '
    FNR == 1 { off = 0 }
    /^$/ { off = 0 }
    /^Enabled: *no/ { off = 1 }
    !off && /^Suites:/ { for (i = 2; i <= NF; i++) print $i }
    /^deb / { i = 2; if ($i ~ /^\[/) { while ($i !~ /\]$/) i++; i++ } print $(i + 1) }
' /etc/apt/sources.list "$src"/*.sources "$src"/*.list 2>/dev/null \
    | grep -Ev "^($codename|$codename-.*|stable|nodistro|/)$" | sort -u | tr '\n' ' ')
echo "foreign_suites=${foreign% }"
echo "leftover_files=$(ls "$src" 2>/dev/null | grep -E '\.(distUpgrade|migrate|disabled|dpkg-old|save)$' | tr '\n' ' ' | sed 's/ $//')"
echo "disabled_sources=$(grep -lE '^Enabled: *no' "$src"/*.sources 2>/dev/null | xargs -r -n1 basename | tr '\n' ' ' | sed 's/ $//')"

lists=$(ls -t /var/lib/apt/lists/*Release 2>/dev/null | head -1)
[ -n "$lists" ] && echo "lists_age_days=$(( ($(date +%s) - $(stat -c %Y "$lists")) / 86400 ))"
upgradable=$(apt list --upgradable 2>/dev/null | tail -n +2)
echo "pending=$(printf '%s' "$upgradable" | grep -c . || true)"
echo "pending_security=$(printf '%s\n' "$upgradable" | grep -c -- '-security' || true)"

# A process that has held apt's lock for over an hour (a release upgrader waiting on a dialog) blocks every update.
holder=$(ps -eo pid=,etimes=,args= 2>/dev/null | awk '$2 > 3600 && /ubuntu-release-upgrader|unattended-upgrade|apt-get|aptitude|dpkg/ && !/awk|unattended-upgrade-shutdown/ { $2 = ""; print; exit }' | cut -c1-120)
echo "stuck_apt_process=$holder"
echo "release_prompt=$(sed -n 's/^Prompt=//p' /etc/update-manager/release-upgrades 2>/dev/null)"

auto=$(apt-config dump 2>/dev/null | sed -n 's/^APT::Periodic::Unattended-Upgrade "\(.*\)";/\1/p')
echo "unattended=${auto:-0}"
log=/var/log/unattended-upgrades/unattended-upgrades.log
if [ -r "$log" ]; then
    last=$(grep -E 'Packages that will be upgraded|All upgrades installed' "$log" | tail -1 | cut -c1-10)
    echo "unattended_last_install=${last:-never}"
else
    echo "unattended_last_install=unknown"
fi

if [ -f /var/run/reboot-required ]; then
    echo "reboot_required=yes"
    echo "reboot_packages=$(sort -u /var/run/reboot-required.pkgs 2>/dev/null | tr '\n' ' ' | sed 's/ $//')"
else
    echo "reboot_required=no"
fi
echo "kernel_running=$(uname -r)"
echo "kernel_newest=$(ls /boot/vmlinuz-* 2>/dev/null | sed 's|/boot/vmlinuz-||' | sort -V | tail -1)"
echo "uptime_days=$(awk '{ print int($1 / 86400) }' /proc/uptime)"
