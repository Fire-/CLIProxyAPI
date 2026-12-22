#!/usr/bin/env bash
# Build tiers for the CLIProxyAPI daemon, modelled on t3code's dist tiers.
#
#   ~/.cli-proxy-api/dist/
#     current/   the build the daemon serves (cli-proxy-api, build-info, config.yaml snapshot)
#     bak/       the build current replaced; first fallback
#     stable/    a pinned known-good build; last fallback
#     .staging/  where a swap assembles the new current before one rename puts it in place
#
# Each tier keeps the config it last ran healthily with (config.yaml). The daemon only puts one
# back when a fallback tier will not boot on the live config, e.g. after a newer build rewrote it.
#
# Usage:
#   tiers.sh swap <binary>          promote a tested build to current (current -> bak)
#   tiers.sh swap-back              put bak back as current (current is dropped)
#   tiers.sh setup-stable [tier]    pin bak (default) or current as stable
#   tiers.sh install-daemon <src>   install the daemon script the LaunchAgent runs
#   tiers.sh status                 tiers, the daemon's status file, rejected build
#
# `swap` only takes a binary that scripts/candidate-test.sh passed (it records the checksum in
# candidate-passes); CLIPROXYAPI_SWAP_UNTESTED=1 overrides. It also refuses while the running
# daemon is not the installed runtime copy, because an older daemon would not watch the tiers:
# install the LaunchAgent first (CLIPROXYAPI_SWAP_FORCE=1 overrides).

set -euo pipefail

VENDOR_DIR="${CLIPROXYAPI_VENDOR_DIR:-$HOME/vendor/cliproxyapi}"
RUNTIME_DIR="${CLIPROXYAPI_HOME:-$HOME/.cli-proxy-api}"
DIST="$RUNTIME_DIR/dist"
CONFIG="$RUNTIME_DIR/config.yaml"
LEGACY_BIN="$VENDOR_DIR/bin/cli-proxy-api"
PASSES="$RUNTIME_DIR/candidate-passes"
DAEMON_COPY="$RUNTIME_DIR/daemon.sh"
PID_FILE="$RUNTIME_DIR/daemon.pid"

umask 077

die() {
	echo "tiers: $*" >&2
	exit 1
}

info_of() { "$1" --help 2>&1 | grep -m1 'CLIProxyAPI Version' || true; }

# Write a tier's build-info: the version line first (the daemon reads line one), then provenance.
write_build_info() {
	local bin="$1" dir="$2" source="$3"
	{
		info_of "$bin"
		echo "sha256: $(shasum -a 256 "$bin" | cut -d' ' -f1)"
		echo "source: $source"
		echo "installed: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
	} >"$dir/build-info"
}

snapshot_into() {
	local dir="$1"
	[[ -f "$CONFIG" ]] || return 0
	cp "$CONFIG" "$dir/config.yaml.tmp" && mv -f "$dir/config.yaml.tmp" "$dir/config.yaml"
}

daemon_is_runtime_copy() {
	local pid cmd
	pid=$(cat "$PID_FILE" 2>/dev/null || true)
	[[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null || return 1
	cmd=$(ps -p "$pid" -o command= 2>/dev/null || true)
	[[ "$cmd" == *"$DAEMON_COPY"* ]]
}

cmd_install_daemon() {
	local src="${1:?install-daemon needs the daemon script path}" tmp
	[[ -f "$src" ]] || die "no daemon script at $src"
	bash -n "$src" || die "$src fails its syntax check"
	mkdir -p "$RUNTIME_DIR"
	if cmp -s "$src" "$DAEMON_COPY"; then
		echo "daemon script already current: $DAEMON_COPY"
		return 0
	fi
	tmp=$(mktemp "$DAEMON_COPY.XXXXXX")
	cp "$src" "$tmp"
	chmod 700 "$tmp"
	mv -f "$tmp" "$DAEMON_COPY"
	echo "installed daemon script: $DAEMON_COPY (a running copy re-execs onto it within one check interval)"
}

cmd_swap() {
	local bin="${1:-$VENDOR_DIR/bin/cli-proxy-api}" sha info
	[[ -x "$bin" ]] || die "no executable at $bin"
	sha=$(shasum -a 256 "$bin" | cut -d' ' -f1)
	if [[ "${CLIPROXYAPI_SWAP_UNTESTED:-0}" != 1 ]] && ! grep -q "^$sha " "$PASSES" 2>/dev/null; then
		die "$bin has not passed candidate-test (sha256 $sha). Run 'mise run candidate-test' first."
	fi
	if [[ "${CLIPROXYAPI_SWAP_FORCE:-0}" != 1 ]] && ! daemon_is_runtime_copy; then
		die "the running daemon is not $DAEMON_COPY, so it would not pick the tiers up. Run 'mise run launchd-install' first."
	fi
	info=$(info_of "$bin")
	[[ -n "$info" ]] || die "$bin does not report a version; refusing to promote it"
	mkdir -p "$DIST"
	chmod 700 "$DIST"

	# The first swap seeds bak straight from the build legacy mode is serving. Seeding it as
	# current first and rotating it out a moment later let the daemon catch the seeded current
	# and restart onto it, then restart again onto the new build: two restarts for one swap.
	local seeded=""
	if [[ ! -x "$DIST/current/cli-proxy-api" && -x "$LEGACY_BIN" ]]; then
		rm -rf "$DIST/.seed"
		mkdir -p "$DIST/.seed"
		cp -p "$LEGACY_BIN" "$DIST/.seed/cli-proxy-api"
		write_build_info "$DIST/.seed/cli-proxy-api" "$DIST/.seed" "$LEGACY_BIN (legacy mode, seeded by the first swap)"
		snapshot_into "$DIST/.seed"
		seeded=1
	fi

	# Assemble off to the side, so the daemon never sees a half-copied current.
	rm -rf "$DIST/.staging"
	mkdir -p "$DIST/.staging"
	cp "$bin" "$DIST/.staging/cli-proxy-api"
	chmod 700 "$DIST/.staging/cli-proxy-api"
	write_build_info "$DIST/.staging/cli-proxy-api" "$DIST/.staging" "$bin"
	[[ -n "$(info_of "$DIST/.staging/cli-proxy-api")" ]] || die "the staged copy does not run"

	if [[ -n "$seeded" ]]; then
		rm -rf "$DIST/bak"
		mv "$DIST/.seed" "$DIST/bak"
		echo "seeded bak from $LEGACY_BIN"
	elif [[ -x "$DIST/current/cli-proxy-api" ]]; then
		# The config the outgoing build is running with right now.
		snapshot_into "$DIST/current"
		rm -rf "$DIST/bak"
		mv "$DIST/current" "$DIST/bak"
	fi
	mv "$DIST/.staging" "$DIST/current"
	echo "swapped: current <- $info"
	echo "The daemon restarts onto it within one check interval (after the hub goes idle), then"
	echo "holds it on probation; watch with 'mise run daemon-status'."
}

cmd_swap_back() {
	[[ -x "$DIST/bak/cli-proxy-api" ]] || die "no bak tier to restore"
	rm -rf "$DIST/current"
	mv "$DIST/bak" "$DIST/current"
	echo "swap-back: current <- $(head -1 "$DIST/current/build-info" 2>/dev/null)"
}

cmd_setup_stable() {
	local from="${1:-bak}"
	[[ "$from" == bak || "$from" == current ]] || die "setup-stable takes bak or current"
	[[ -x "$DIST/$from/cli-proxy-api" ]] || die "no $from tier"
	rm -rf "$DIST/.stable"
	cp -Rp "$DIST/$from" "$DIST/.stable"
	rm -rf "$DIST/stable"
	mv "$DIST/.stable" "$DIST/stable"
	echo "stable pinned from $from: $(head -1 "$DIST/stable/build-info" 2>/dev/null)"
}

cmd_status() {
	local t
	for t in current bak stable; do
		if [[ -x "$DIST/$t/cli-proxy-api" ]]; then
			printf '%-8s %s\n' "$t" "$(head -1 "$DIST/$t/build-info" 2>/dev/null || echo '(no build-info)')"
		else
			printf '%-8s -\n' "$t"
		fi
	done
	[[ -x "$DIST/current/cli-proxy-api" ]] || echo "(no tiers yet: the daemon serves $LEGACY_BIN in legacy mode)"
	if [[ -f "$RUNTIME_DIR/daemon.rejected" ]]; then
		echo "rejected build sha256: $(cat "$RUNTIME_DIR/daemon.rejected")"
	fi
	if [[ -f "$RUNTIME_DIR/daemon.status" ]]; then
		echo "daemon status:"
		sed 's/^/  /' "$RUNTIME_DIR/daemon.status"
	fi
}

case "${1:-}" in
swap) shift; cmd_swap "$@" ;;
swap-back) cmd_swap_back ;;
setup-stable) shift; cmd_setup_stable "$@" ;;
install-daemon) shift; cmd_install_daemon "$@" ;;
status) cmd_status ;;
*) sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
