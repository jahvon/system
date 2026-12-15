---
name: os-updates
description: Keep Jahvon's machines patched — routine OS and security updates on devbox and workbox (apt, kernels, reboots) and the Mac (Homebrew, macOS). Use when asked to update or patch the servers, apply security updates, handle "reboot required", check for CVE fixes, or run the regular update round, and whenever a server shows pending security updates or a stalled release upgrade. Not for release upgrades (24.04 → 26.04), which are planned separately.
---

# OS and security updates

A round goes check → fix sources → upgrade → reboot → verify, one machine at a time, workbox before
devbox. Run refs from the `system` workspace, or qualify them (`system/server:updates`).

## 1. Check

```sh
flow check server:updates workbox
flow check server:updates devbox
```

Read-only. It exits 1 and prints `[WARN]` lines when a server needs attention. `pending_security`
is the number to drive to zero. Unattended upgrades install security fixes daily, but only while the
sources are healthy: `unattended_last_install: never`, or a date long past, means they've stopped working.
When package lists are stale, the pending counts are unknown, not zero. A `stuck_apt_process` (such as a
desktop release upgrader waiting on a dialog nobody can see) holds apt's lock until it exits. Have the
user cancel it from the desktop (`flow open devbox:desktop`), which also restores the sources it rewrote.

Servers should never offer release upgrades on their own. If the check flags `Prompt`, the user runs:
`ssh -t <server> "sudo sed -i 's/^Prompt=.*/Prompt=never/' /etc/update-manager/release-upgrades"`.

## 2. Fix sources first

If it reports `foreign_suites`, `leftover_files` or `disabled_sources`, a release upgrade stopped halfway.
Every `apt full-upgrade` would then try to finish it, and unattended upgrades find nothing to install.
Restore the pre-upgrade files before upgrading anything:

- `<file>.distUpgrade` is the original of each `.sources` file. Copy it back over `<file>`.
- `<name>.list.migrate` holds the original line of a `.list` the upgrader couldn't convert.
- Delete the leftover `.distUpgrade`, `.migrate` and `.disabled` files only after `apt-get update` succeeds and a re-check is clean.

Show the user each file's diff before they restore it.

## 3. Upgrade (needs the user)

The agent has no passwordless sudo for apt, so never route around that. Hand over this command. The
user runs it in their own terminal, not with the `!` prefix, which can't answer the sudo prompt:

```sh
ssh -t <server> 'sudo apt-get update && sudo apt-get full-upgrade -y'
```

Before that, preview the upgrade without sudo: `flow run server:command <server> 'apt-get -s full-upgrade | tail -3'`.
Stop and report if the preview breaks, removes packages you don't expect, or crosses releases. Re-run the
check afterwards and confirm `pending: 0`.

## 4. Reboot when required

```sh
flow reboot kube/k3s:node --node=workbox    # drains, reboots, waits for a new boot, uncordons
flow reboot kube/k3s:node --node=devbox     # cordons and snapshots etcd instead of draining
```

Do workbox first, then devbox, never both at once. Rebooting devbox takes the control plane and Pi-hole
(home DNS) down for a few minutes, and restarts its Claude Remote Control servers. Say so first.
Workloads drained off workbox stay on devbox until something reschedules them.

## 5. Verify

- `flow check server:updates <server>` reports `[OK]`.
- `kubectl get nodes` shows both Ready and schedulable, and every pod is Running.
- Pi-hole answers: `dig @192.168.68.137 example.com +short`.
- After a devbox reboot, `flow show server:claude devbox` exits 0.

## The Mac

`flow update system` covers Homebrew, runtimes and CLIs (see `system-setup`). For macOS itself, list
updates with `softwareupdate -l`. The user installs them, because they need a password and usually a restart.

## Out of scope

Release upgrades (`do-release-upgrade`) rewrite most of the system. On devbox that means the control
plane. Plan them as their own session, with an etcd snapshot and a backup, never mid-round.
