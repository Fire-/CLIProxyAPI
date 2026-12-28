#!/usr/bin/env bash
# Install per-user LaunchAgents from plist files kept in a repo.
#
# The repo copy is the source of truth. It may hold @NAME@ placeholders for machine-specific
# paths; each is filled from the environment variable of the same name, and an unset one stops
# the install. @GENERATED_NOTE@ becomes a line naming the source file. The installed copy in
# ~/Library/LaunchAgents is always generated: never edit it, edit the repo copy and reinstall.
#
# Tool-agnostic on purpose, so other vendored tools (t3code next) can carry a copy on their own
# dev-infra overlay. See launchd/template.plist for the keys a daemon needs.
#
# Usage:
#   launchd.sh render <plist>     print the filled plist
#   launchd.sh write <plist>      write it to ~/Library/LaunchAgents (prints changed/unchanged)
#   launchd.sh load <plist>       (re)load the installed job: bootout if loaded, then bootstrap
#   launchd.sh install <plist>    write + load
#   launchd.sh uninstall <plist>  bootout (SIGTERM, then SIGKILL after ExitTimeOut) and remove
#   launchd.sh status <plist>     whether it is installed, current, and loaded
#
# Reloading stops the job's process. A daemon that must not drop its server should be told to
# hand it off before `load` (the CLIProxyAPI daemon does that on SIGUSR1; see launchd-install).

set -euo pipefail

AGENTS_DIR="${LAUNCHD_AGENTS_DIR:-$HOME/Library/LaunchAgents}"
DOMAIN="gui/$(id -u)"

die() {
	echo "launchd: $*" >&2
	exit 1
}

render() {
	local src="$1"
	[[ -f "$src" ]] || die "no plist at $src"
	# Repo-relative, so installs from two checkouts of the same commit render identically.
	GENERATED_NOTE="Generated from $(basename "$(dirname "$src")")/$(basename "$src") by scripts/launchd.sh." \
		python3 - "$src" <<'PY'
import os, re, sys
text = open(sys.argv[1]).read()
missing = sorted({m for m in re.findall(r"@([A-Z][A-Z0-9_]*)@", text) if not os.environ.get(m)})
if missing:
    sys.exit("launchd: unset placeholder variable(s): " + ", ".join(missing))
def fill(m):
    v = os.environ[m.group(1)]
    return v.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
sys.stdout.write(re.sub(r"@([A-Z][A-Z0-9_]*)@", fill, text))
PY
}

label_of() { plutil -extract Label raw -o - "$1"; }

target_of() { echo "$AGENTS_DIR/$(label_of "$1").plist"; }

cmd_render() { render "$1"; }

cmd_write() {
	local src="$1" tmp target
	tmp=$(mktemp "${TMPDIR:-/tmp}/launchd-plist.XXXXXX")
	render "$src" >"$tmp" || { rm -f "$tmp"; exit 1; }
	plutil -lint -s "$tmp" || { rm -f "$tmp"; die "rendered plist does not lint"; }
	target=$(target_of "$tmp")
	mkdir -p "$AGENTS_DIR"
	if cmp -s "$tmp" "$target"; then
		rm -f "$tmp"
		echo "unchanged: $target"
		return 0
	fi
	chmod 644 "$tmp"
	mv -f "$tmp" "$target"
	echo "changed: $target"
}

is_loaded() { launchctl print "$DOMAIN/$1" >/dev/null 2>&1; }

cmd_load() {
	local tmp target label
	tmp=$(mktemp "${TMPDIR:-/tmp}/launchd-plist.XXXXXX")
	render "$1" >"$tmp" || { rm -f "$tmp"; exit 1; }
	label=$(label_of "$tmp")
	target=$(target_of "$tmp")
	rm -f "$tmp"
	[[ -f "$target" ]] || die "$target is not installed; run write first"
	if is_loaded "$label"; then
		launchctl bootout "$DOMAIN/$label" || true
		# bootout returns before the job is fully gone; bootstrap fails while it lingers.
		for _ in $(seq 1 40); do is_loaded "$label" || break; sleep 0.25; done
	fi
	launchctl bootstrap "$DOMAIN" "$target"
	echo "loaded: $label"
}

cmd_uninstall() {
	local tmp target label
	tmp=$(mktemp "${TMPDIR:-/tmp}/launchd-plist.XXXXXX")
	render "$1" >"$tmp" || { rm -f "$tmp"; exit 1; }
	label=$(label_of "$tmp")
	target=$(target_of "$tmp")
	rm -f "$tmp"
	if is_loaded "$label"; then
		launchctl bootout "$DOMAIN/$label" || true
		echo "unloaded: $label"
	fi
	if [[ -f "$target" ]]; then
		rm -f "$target"
		echo "removed: $target"
	fi
}

cmd_status() {
	local tmp target label
	tmp=$(mktemp "${TMPDIR:-/tmp}/launchd-plist.XXXXXX")
	render "$1" >"$tmp" || { rm -f "$tmp"; exit 1; }
	label=$(label_of "$tmp")
	target=$(target_of "$tmp")
	if [[ ! -f "$target" ]]; then
		echo "$label: not installed"
	elif cmp -s "$tmp" "$target"; then
		echo "$label: installed, matches the repo copy"
	else
		echo "$label: installed, DIFFERS from the repo copy (reinstall, do not edit it)"
	fi
	rm -f "$tmp"
	if is_loaded "$label"; then
		launchctl print "$DOMAIN/$label" | sed -n 's/^[[:space:]]*\(state\|pid\|last exit code\|runs\) = /  \1 = /p'
	else
		echo "  not loaded"
	fi
}

[[ $# -ge 2 ]] || { sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
case "$1" in
render) cmd_render "$2" ;;
write) cmd_write "$2" ;;
load) cmd_load "$2" ;;
install) cmd_write "$2" && cmd_load "$2" ;;
uninstall) cmd_uninstall "$2" ;;
status) cmd_status "$2" ;;
*) die "unknown command $1" ;;
esac
