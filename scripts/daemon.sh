#!/usr/bin/env bash
# CLIProxyAPI supervisor daemon.
#
# Keeps the vendored proxy answering on 127.0.0.1:8317 so T3 Code's usage hub can read pooled
# quotas, and so agents can route traffic through it:
#   - runs the build in the `current` tier of ~/.cli-proxy-api/dist, and restarts onto it when
#     `mise run swap` replaces it (any mtime or size change counts)
#   - puts every newly started current build on probation: for CLIPROXYAPI_PROBATION_SECS it is
#     probed with real requests, and CLIPROXYAPI_PROBATION_FAILS consecutive failures reject it
#   - falls back current -> bak -> stable when a build will not boot, crash-loops, or fails
#     probation; a fallback tier that will not boot on the live config is retried once on the
#     config snapshot kept in its tier (the live config is backed up first)
#   - remembers a rejected build by checksum, so a restart of this daemon does not retry it;
#     the next swap clears that by replacing the build
#   - writes what it is doing to daemon-status.json and raises a notification on fallback,
#     rejection, and a passed probation
#   - re-execs itself when this script changes, adopting the live server
#   - on SIGUSR1, exits and leaves the server running, so a successor (launchd, or a re-run of
#     `mise run launchd-install`) can adopt it without dropping a request
#
# Before the first swap there are no tiers yet, and the daemon runs in legacy mode: the binary in
# $VENDOR_DIR/bin, with bin/cli-proxy-api.bak as its one fallback, as earlier versions did. It
# moves onto the tiers by itself as soon as dist/current appears.
#
# Build-triggered restarts wait for the hub to go idle first (the in-flight gauge from
# overlay/inflight); crash restarts and an explicit stop do not. The server also drains in-flight
# requests after SIGTERM (server.shutdown-timeout), and STOP_GRACE must stay above that budget.
#
# Supervised by launchd through the per-user LaunchAgent (`mise run launchd-install`); the plist
# sets AbandonProcessGroup so the server outlives a daemon restart and can be adopted. Also runs
# detached on its own (`mise run daemon`) where no LaunchAgent is installed.
#
# macOS-first (BSD `stat`, `lsof`, `date -j`); the stat and date helpers fall back to GNU
# coreutils.

set -euo pipefail

# ── Configuration ──────────────────────────────────────────────────────────
VENDOR_DIR="${CLIPROXYAPI_VENDOR_DIR:-$HOME/vendor/cliproxyapi}"
RUNTIME_DIR="${CLIPROXYAPI_HOME:-$HOME/.cli-proxy-api}"
DIST="$RUNTIME_DIR/dist"
LEGACY_BIN="$VENDOR_DIR/bin/cli-proxy-api"
LEGACY_BAK="$VENDOR_DIR/bin/cli-proxy-api.bak"
CONFIG="$RUNTIME_DIR/config.yaml"
KEY_FILE="$RUNTIME_DIR/management-key.txt"
CLIENT_KEY_FILE="$RUNTIME_DIR/client-key.txt"
PID_FILE="$RUNTIME_DIR/daemon.pid"
LOG_FILE="$RUNTIME_DIR/daemon.log"
SERVER_LOG="$RUNTIME_DIR/daemon.log.server"
STATUS_FILE="$RUNTIME_DIR/daemon-status.json"
REJECTED_FILE="$RUNTIME_DIR/daemon.rejected"
PORT="${CLIPROXYAPI_PORT:-8317}"
PROBE_HOST="127.0.0.1"
# Probe the management API, not just the port: that is the surface T3 reads, and a server that
# serves /v1/models while 401ing management is useless for Limits.
HEALTH_URL="http://$PROBE_HOST:$PORT/v0/management/auth-files"
INFLIGHT_URL="http://$PROBE_HOST:$PORT/v0/management/inflight"
MODELS_URL="http://$PROBE_HOST:$PORT/v1/models"
MESSAGES_URL="http://$PROBE_HOST:$PORT/v1/messages"
BIN_CHECK_INTERVAL="${CLIPROXYAPI_BIN_CHECK_INTERVAL:-30}"
HEALTH_TIMEOUT="${CLIPROXYAPI_HEALTH_TIMEOUT:-60}"
# How long a restart waits for in-flight requests to finish. A streaming turn runs for minutes.
IDLE_WAIT_TIMEOUT="${CLIPROXYAPI_IDLE_TIMEOUT:-1800}"
# Above the server's drain budget (server.shutdown-timeout, 120s here) or this undoes the drain.
STOP_GRACE="${CLIPROXYAPI_STOP_GRACE:-150}"
FALLBACK_AFTER_CRASHES="${CLIPROXYAPI_FALLBACK_AFTER_CRASHES:-2}"
PROBATION_SECS="${CLIPROXYAPI_PROBATION_SECS:-300}"
PROBATION_FAILS="${CLIPROXYAPI_PROBATION_FAILS:-2}"
# A one-token request through a pooled account at the start and the end of probation. Empty
# disables it (a hub with no accounts has nothing to send it through).
SMOKE_MODEL="${CLIPROXYAPI_SMOKE_MODEL-claude-haiku-5-5}"
LOG_MAX_BYTES="${CLIPROXYAPI_LOG_MAX_BYTES:-$((8 * 1024 * 1024))}"
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

# ── State ──────────────────────────────────────────────────────────────────
server_pid=""
active_tier=""
last_primary_sig=""
probation_until=0
probation_fails=0
crash_backoff=3
crash_count=0
state="starting"
message=""
# Set when the management API rejects the key, with the file revisions that were rejected:
# five failed attempts ban this IP for 30 minutes, so the daemon asks once per revision.
auth_rejected=0
rejected_key_sig=
# Earlier daemons passed --binary-baseline on a self-re-exec. This one reads the live server's
# tier from its command line instead, so the argument is accepted and ignored.

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >&2; }

mtime_of() {
	local v
	v=$(stat -f %m "$1" 2>/dev/null || true)
	[[ "$v" =~ ^[0-9]+$ ]] || v=$(stat -c %Y "$1" 2>/dev/null || true)
	[[ "$v" =~ ^[0-9]+$ ]] || v=0
	echo "$v"
}

size_of() {
	local v
	v=$(stat -f %z "$1" 2>/dev/null || true)
	[[ "$v" =~ ^[0-9]+$ ]] || v=$(stat -c %s "$1" 2>/dev/null || true)
	[[ "$v" =~ ^[0-9]+$ ]] || v=0
	echo "$v"
}

sha_of() { shasum -a 256 "$1" 2>/dev/null | cut -d' ' -f1; }

# ── Tiers ──────────────────────────────────────────────────────────────────
tier_mode() { [[ -x "$DIST/current/cli-proxy-api" ]]; }

primary_tier() { if tier_mode; then echo current; else echo legacy; fi; }

bin_of() {
	case "$1" in
	current | bak | stable) echo "$DIST/$1/cli-proxy-api" ;;
	legacy) echo "$LEGACY_BIN" ;;
	legacy-bak) echo "$LEGACY_BAK" ;;
	esac
}

next_tier() {
	case "$1" in
	current) echo bak ;;
	bak) echo stable ;;
	legacy) echo legacy-bak ;;
	*) echo "" ;;
	esac
}

version_of() {
	local info
	case "$1" in
	current | bak | stable) info=$(head -1 "$DIST/$1/build-info" 2>/dev/null || true) ;;
	*) info="legacy bin/" ;;
	esac
	echo "${info:-unknown}"
}

# Identity of the primary build: a swap, a swap-back and a rebuild all change mtime or size.
primary_sig() {
	local bin
	bin=$(bin_of "$(primary_tier)")
	echo "$(primary_tier):$(mtime_of "$bin"):$(size_of "$bin")"
}

is_rejected() {
	local sha
	[[ -f "$REJECTED_FILE" ]] || return 1
	sha=$(sha_of "$1")
	[[ -n "$sha" && "$sha" == "$(cat "$REJECTED_FILE" 2>/dev/null)" ]]
}

reject() {
	local bin="$1" tmp
	tmp=$(mktemp "$REJECTED_FILE.XXXXXX") || return 0
	sha_of "$bin" >"$tmp" && mv -f "$tmp" "$REJECTED_FILE"
}

# Which tier a running server came from, read from its command line.
tier_of_pid() {
	local cmd t
	cmd=$(ps -p "$1" -o command= 2>/dev/null || true)
	for t in current bak stable legacy legacy-bak; do
		if [[ "$cmd" == "$(bin_of "$t") "* || "$cmd" == "$(bin_of "$t")" ]]; then
			echo "$t"
			return
		fi
	done
	echo unknown
}

# ── Status and notifications ───────────────────────────────────────────────
json_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\n\t' '  '; }

iso_of() {
	date -u -r "$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo ""
}

write_status() {
	local tmp probation="" supervisor="detached" rejected=""
	if ((probation_until > 0)); then probation=$(iso_of $(($(date +%s) + probation_until - SECONDS))); fi
	[[ "${XPC_SERVICE_NAME:-}" == *cliproxyapi* ]] && supervisor="launchd:$XPC_SERVICE_NAME"
	[[ -f "$REJECTED_FILE" ]] && rejected=$(cat "$REJECTED_FILE" 2>/dev/null || true)
	tmp=$(mktemp "$STATUS_FILE.XXXXXX") || return 0
	cat >"$tmp" <<EOF
{
  "updated_at": "$(iso_of "$(date +%s)")",
  "state": "$state",
  "tier": "$active_tier",
  "version": "$(json_escape "$(version_of "$active_tier")")",
  "server_pid": "${server_pid}",
  "daemon_pid": "$$",
  "supervisor": "$supervisor",
  "port": $PORT,
  "probation_until": "$probation",
  "rejected_sha256": "$rejected",
  "message": "$(json_escape "$message")"
}
EOF
	mv -f "$tmp" "$STATUS_FILE"
}

set_state() {
	state="$1"
	message="$2"
	log "[$state] $message"
	write_status
}

notify() {
	local title="CLIProxyAPI hub" text="$1"
	[[ "${CLIPROXYAPI_NOTIFY:-1}" == 0 ]] && return 0
	if [[ -n "${CLIPROXYAPI_NOTIFY_CMD:-}" ]]; then
		"$CLIPROXYAPI_NOTIFY_CMD" "$title" "$text" >/dev/null 2>&1 </dev/null &
	elif command -v osascript >/dev/null 2>&1; then
		local t m
		t=$(printf '%s' "$title" | sed 's/\\/\\\\/g; s/"/\\"/g')
		m=$(printf '%s' "$text" | sed 's/\\/\\\\/g; s/"/\\"/g')
		osascript -e "display notification \"$m\" with title \"$t\"" >/dev/null 2>&1 </dev/null &
	fi
	return 0
}

# ── Server management ──────────────────────────────────────────────────────
# A PID from a file or a port lookup can be recycled. Fails open when ps tells us nothing,
# closed on a positive mismatch.
looks_like_our_server() {
	local pid="${1:-}" cmd
	[[ -n "$pid" ]] || return 1
	cmd=$(ps -p "$pid" -o command= 2>/dev/null | tr -d ' ')
	[[ -z "$cmd" ]] && return 0
	[[ "$cmd" == *cli-proxy-api* ]]
}

start_server() {
	local tier="$1" bin
	bin=$(bin_of "$tier")
	# Append, not truncate: both log writers being O_APPEND is what lets trim_logs truncate in place.
	"$bin" --config "$CONFIG" >>"$SERVER_LOG" 2>&1 &
	server_pid=$!
	active_tier="$tier"
	log "Started tier '$tier' (PID $server_pid) on port $PORT: $(version_of "$tier")"
}

stop_server() {
	if [[ -n "${server_pid:-}" ]] && kill -0 "$server_pid" 2>/dev/null; then
		if ! looks_like_our_server "$server_pid"; then
			log "PID $server_pid is not cli-proxy-api any more - leaving it alone"
			server_pid=""
			return 0
		fi
		log "Stopping server (PID $server_pid)..."
		kill "$server_pid" 2>/dev/null || true
		local i=0 limit=$((STOP_GRACE * 4))
		while kill -0 "$server_pid" 2>/dev/null && [[ $i -lt $limit ]]; do
			sleep 0.25
			i=$((i + 1))
		done
		if kill -0 "$server_pid" 2>/dev/null; then
			log "Server still running after ${STOP_GRACE}s - force killing (PID $server_pid)"
			kill -9 "$server_pid" 2>/dev/null || true
			wait "$server_pid" 2>/dev/null || true
		fi
	fi
	server_pid=""
}

adopt_server() {
	local pid
	pid=$(lsof -tiTCP:"$PORT" -sTCP:LISTEN 2>/dev/null | head -1 || true)
	if looks_like_our_server "$pid" && kill -0 "$pid" 2>/dev/null; then
		server_pid="$pid"
		return 0
	fi
	return 1
}

# ── Probes ─────────────────────────────────────────────────────────────────
probes_health() {
	local key code sig
	key=$(cat "$KEY_FILE" 2>/dev/null || true)
	if [[ -n "$key" ]]; then
		sig="$(mtime_of "$KEY_FILE"):$(mtime_of "$CONFIG")"
		if ((auth_rejected)) && [[ "$sig" == "$rejected_key_sig" ]]; then
			return 1
		fi
		# -K - feeds curl its header on stdin; argv is world-readable through ps.
		code=$(printf 'header = "Authorization: Bearer %s"\n' "$key" |
			curl -s -o /dev/null -w '%{http_code}' --max-time 3 -K - "$HEALTH_URL" 2>/dev/null || true)
		if [[ "$code" == "401" || "$code" == "403" ]]; then
			auth_rejected=1
			rejected_key_sig="$sig"
			log "Management API rejected the key (HTTP $code) - $KEY_FILE does not match $CONFIG; not asking again until one of them changes"
		fi
		[[ "$code" == "200" ]]
		return
	fi
	code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$MODELS_URL" 2>/dev/null || true)
	[[ -n "$code" && "$code" != "000" ]]
}

# What a client sees: the model list behind the client key.
probe_models() {
	local key body
	key=$(cat "$CLIENT_KEY_FILE" 2>/dev/null || true)
	[[ -n "$key" ]] || return 0
	body=$(printf 'header = "Authorization: Bearer %s"\n' "$key" |
		curl -s --max-time 5 -K - "$MODELS_URL" 2>/dev/null || true)
	[[ "$body" == *'"data"'* ]]
}

# One real request through a pooled account.
probe_smoke() {
	local key code
	[[ -n "$SMOKE_MODEL" ]] || return 0
	key=$(cat "$CLIENT_KEY_FILE" 2>/dev/null || true)
	[[ -n "$key" ]] || return 0
	code=$(printf 'header = "x-api-key: %s"\nheader = "anthropic-version: 2023-06-01"\nheader = "content-type: application/json"\n' "$key" |
		curl -s -o /dev/null -w '%{http_code}' --max-time 60 -K - "$MESSAGES_URL" \
			--data-binary "{\"model\":\"$SMOKE_MODEL\",\"max_tokens\":8,\"messages\":[{\"role\":\"user\",\"content\":\"Reply with OK.\"}]}" 2>/dev/null || true)
	if [[ "$code" != 200 ]]; then
		log "Smoke request on $SMOKE_MODEL answered HTTP ${code:-none}"
		return 1
	fi
}

health_check() {
	local started=$SECONDS
	while ((SECONDS - started < HEALTH_TIMEOUT)); do
		probes_health && return 0
		# An empty PID is not a live process: `kill -0 0` would signal our own process group.
		if [[ -z "$server_pid" ]] || ! kill -0 "$server_pid" 2>/dev/null; then
			return 1
		fi
		sleep 1
	done
	return 1
}

# ── Idle gate ──────────────────────────────────────────────────────────────
inflight_count() {
	local key body
	key=$(cat "$KEY_FILE" 2>/dev/null || true)
	[[ -n "$key" ]] || return 0
	body=$(printf 'header = "Authorization: Bearer %s"\n' "$key" |
		curl -s --max-time 3 -K - "$INFLIGHT_URL" 2>/dev/null || true)
	printf '%s' "$body" | sed -n 's/.*"inflight":\([0-9][0-9]*\).*/\1/p'
}

# Wait for the hub to finish what it is serving before a restart. A hub that cannot be asked is
# not waited for: the gate protects traffic actually being served.
wait_for_idle() {
	local count unknown=0 started=$SECONDS waited next_log=30
	while :; do
		waited=$((SECONDS - started))
		count=$(inflight_count)
		if [[ -z "$count" ]]; then
			unknown=$((unknown + 1))
			if ((unknown >= 3)); then
				log "Hub does not report in-flight requests - restarting without waiting"
				return 0
			fi
		elif ((count == 0)); then
			((waited > 0)) && log "Hub is idle after ${waited}s - restarting"
			return 0
		else
			unknown=0
			if ((waited == 0)); then
				log "Hub is serving ${count} request(s) - waiting up to ${IDLE_WAIT_TIMEOUT}s"
			elif ((waited >= next_log)); then
				log "Still serving ${count} request(s) after ${waited}s"
				next_log=$((waited + 30))
			fi
		fi
		if ((waited >= IDLE_WAIT_TIMEOUT)); then
			log "Waited ${waited}s for an idle hub - restarting anyway"
			return 0
		fi
		sleep 1
	done
}

# ── Config snapshots ───────────────────────────────────────────────────────
# The config a tier last ran healthily with. Written when a current build passes probation, and
# by `mise run swap` for the build it moves to bak.
snapshot_config() {
	local tier="$1" tmp
	[[ -d "$DIST/$tier" && -f "$CONFIG" ]] || return 0
	tmp=$(mktemp "$DIST/$tier/config.yaml.XXXXXX") || return 0
	if cp "$CONFIG" "$tmp" && mv -f "$tmp" "$DIST/$tier/config.yaml"; then
		log "Saved the live config as tier '$tier's snapshot"
	else
		rm -f "$tmp"
	fi
}

# Put a tier's snapshot in place of the live config, backing the live one up first. Only used
# when that tier will not boot on the live config, e.g. a newer build rewrote it.
restore_config() {
	local tier="$1" snap backup tmp
	snap="$DIST/$tier/config.yaml"
	[[ -f "$snap" ]] || return 1
	cmp -s "$snap" "$CONFIG" && return 1
	backup="$CONFIG.pre-$tier-$(date '+%Y%m%d-%H%M%S')"
	cp -p "$CONFIG" "$backup" || return 1
	tmp=$(mktemp "$CONFIG.XXXXXX") || return 1
	if cp "$snap" "$tmp" && mv -f "$tmp" "$CONFIG"; then
		log "Restored tier '$tier's config snapshot; the live config was saved to $backup"
		return 0
	fi
	rm -f "$tmp"
	return 1
}

# Legacy mode keeps one fallback: the last binary that proved healthy.
snapshot_legacy_bak() {
	local tmp
	if [[ ! -x "$LEGACY_BIN" ]] || cmp -s "$LEGACY_BIN" "$LEGACY_BAK" 2>/dev/null; then
		return 0
	fi
	tmp=$(mktemp "$LEGACY_BAK.XXXXXX") || return 0
	if cp "$LEGACY_BIN" "$tmp" && mv -f "$tmp" "$LEGACY_BAK"; then
		log "Saved the healthy build to $LEGACY_BAK"
	else
		rm -f "$tmp"
	fi
}

trim_logs() {
	local f
	for f in "$LOG_FILE" "$SERVER_LOG"; do
		[[ -f "$f" ]] || continue
		if [[ $(size_of "$f") -gt $LOG_MAX_BYTES ]]; then
			: >"$f"
			log "Trimmed $f at $((LOG_MAX_BYTES / 1024 / 1024)) MiB"
		fi
	done
}

# ── Transitions ────────────────────────────────────────────────────────────
# Start a tier and wait for it to answer. A tier that will not answer on the live config gets
# one more try on its own config snapshot.
try_tier() {
	local tier="$1" bin
	bin=$(bin_of "$tier")
	[[ -x "$bin" ]] || return 1
	start_server "$tier"
	health_check && return 0
	log "Tier '$tier' failed its health check"
	stop_server
	if restore_config "$tier"; then
		start_server "$tier"
		if health_check; then
			message="tier '$tier' only came up on its own config snapshot"
			return 0
		fi
		log "Tier '$tier' failed on its config snapshot too"
		stop_server
	fi
	return 1
}

# Walk down from a tier until one serves.
run_chain() {
	local tier="$1"
	while [[ -n "$tier" ]]; do
		if try_tier "$tier"; then
			return 0
		fi
		tier=$(next_tier "$tier")
	done
	return 1
}

fall_back() {
	local from="$1" why="$2" next
	next=$(next_tier "$from")
	probation_until=0
	if [[ -n "$next" ]] && run_chain "$next"; then
		set_state fallback "$why; serving tier '$active_tier' ($(version_of "$active_tier"))"
		notify "Fell back to $active_tier: $why"
		return 0
	fi
	set_state critical "$why; no fallback tier is healthy either"
	notify "CRITICAL: $why, and no fallback build is healthy. The hub is down."
	return 1
}

begin_probation() {
	probation_until=$((SECONDS + PROBATION_SECS))
	probation_fails=0
	if ! probe_smoke; then
		probation_fails=1
	fi
	set_state probation "tier '$active_tier' ($(version_of "$active_tier")) is on probation for ${PROBATION_SECS}s"
}

probation_tick() {
	local ok=1 ending=0
	((SECONDS >= probation_until)) && ending=1
	probes_health || ok=0
	probe_models || ok=0
	if ((ok && ending)); then
		probe_smoke || ok=0
	fi
	if ((ok)); then
		probation_fails=0
		if ((ending)); then
			probation_until=0
			if [[ "$active_tier" == current ]]; then
				snapshot_config current
			else
				snapshot_legacy_bak
			fi
			rm -f "$REJECTED_FILE"
			set_state healthy "tier '$active_tier' ($(version_of "$active_tier")) passed probation"
			notify "Passed probation: $(version_of "$active_tier")"
		fi
		return 0
	fi
	probation_fails=$((probation_fails + 1))
	log "Probation probe failed ($probation_fails of $PROBATION_FAILS)"
	if ((probation_fails >= PROBATION_FAILS)); then
		local failed="$active_tier"
		reject "$(bin_of "$failed")"
		wait_for_idle
		stop_server
		fall_back "$failed" "$(version_of "$failed") failed probation"
	fi
}

# Restart onto the primary tier (the current build, or legacy bin/ before the first swap).
go_primary() {
	local primary bin
	primary=$(primary_tier)
	bin=$(bin_of "$primary")
	last_primary_sig=$(primary_sig)
	if is_rejected "$bin"; then
		log "Tier '$primary' holds the build that was rejected earlier - not retrying it"
		if [[ -z "$server_pid" ]] || ! kill -0 "$server_pid" 2>/dev/null; then
			fall_back "$primary" "$(version_of "$primary") was rejected earlier" || true
		fi
		return 0
	fi
	if [[ -n "${server_pid:-}" ]] && kill -0 "$server_pid" 2>/dev/null; then
		wait_for_idle
	fi
	stop_server
	crash_count=0
	crash_backoff=3
	message=""
	start_server "$primary"
	if health_check; then
		begin_probation
		return 0
	fi
	log "Tier '$primary' failed its health check"
	reject "$bin"
	stop_server
	fall_back "$primary" "$(version_of "$primary") would not boot" || true
}

# ── Main ───────────────────────────────────────────────────────────────────
release_pid_file() {
	if [[ -f "$PID_FILE" ]] && [[ "$(cat "$PID_FILE" 2>/dev/null || echo)" == "$$" ]]; then
		rm -f "$PID_FILE"
	fi
}

cleanup() {
	log "Daemon shutting down..."
	stop_server
	state="stopped"
	message="daemon stopped"
	write_status
	release_pid_file
	exit 0
}

handoff() {
	log "Handing the server (PID ${server_pid:-none}) off to a successor and exiting"
	release_pid_file
	exit 0
}
trap cleanup SIGTERM SIGINT
trap handoff SIGUSR1

if [[ ! -f "$CONFIG" ]]; then
	log "ERROR: no config at $CONFIG - start from $VENDOR_DIR/config.local.example.yaml"
	exit 1
fi
if ! tier_mode && [[ ! -x "$LEGACY_BIN" ]]; then
	log "ERROR: no build in $DIST/current or $LEGACY_BIN - build one and run 'mise run swap'"
	exit 1
fi

if [[ -f "$PID_FILE" ]]; then
	existing=$(cat "$PID_FILE" 2>/dev/null || echo "")
	if [[ -n "$existing" ]] && [[ "$existing" != "$$" ]] && kill -0 "$existing" 2>/dev/null; then
		log "Daemon already running (PID $existing). Exiting."
		exit 1
	fi
	log "Stale PID file found, removing"
	rm -f "$PID_FILE"
fi

mkdir -p "$RUNTIME_DIR"
# Secrets and logs live here; write a per-process PID file and rename it into place so a
# pre-planted symlink cannot be followed.
umask 077
echo $$ >"$PID_FILE.$$" && mv -f "$PID_FILE.$$" "$PID_FILE"
log "Daemon started (PID $$, $(tier_mode && echo "tiers in $DIST" || echo "legacy mode: $LEGACY_BIN")) - checking every ${BIN_CHECK_INTERVAL}s"
tier_mode || log "No tiers yet: serving $LEGACY_BIN until 'mise run swap' creates $DIST/current"

last_self_mtime=$(mtime_of "$SELF")
previous_state=$(sed -n 's/.*"state": "\([a-z]*\)".*/\1/p' "$STATUS_FILE" 2>/dev/null || true)

if adopt_server; then
	tier=$(tier_of_pid "$server_pid")
	primary=$(primary_tier)
	log "Adopted the server on port $PORT (PID $server_pid, tier '$tier')"
	last_primary_sig=$(primary_sig)
	if ! probes_health; then
		log "Adopted server is not answering the management API"
		stop_server
		go_primary
	elif [[ "$tier" == "$primary" ]]; then
		active_tier="$tier"
		started=$(ps -p "$server_pid" -o lstart= 2>/dev/null | sed 's/^ *//; s/ *$//')
		started_epoch=$(date -j -f "%a %b %d %T %Y" "$started" "+%s" 2>/dev/null || date -d "$started" "+%s" 2>/dev/null || echo 0)
		if [[ "$started_epoch" -gt 0 && "$(mtime_of "$(bin_of "$tier")")" -gt "$started_epoch" ]]; then
			log "Adopted server started before the build now in tier '$tier' - restarting onto it"
			go_primary
		elif [[ "$previous_state" == probation ]]; then
			log "Adopted server was on probation when the previous daemon left - starting it over"
			begin_probation
		else
			set_state healthy "adopted tier '$tier' ($(version_of "$tier"))"
		fi
	elif [[ "$tier" != unknown && "$tier" != "$primary" ]] && is_rejected "$(bin_of "$primary")"; then
		active_tier="$tier"
		set_state fallback "adopted tier '$tier'; tier '$primary' holds a rejected build"
	else
		log "Adopted server is not running tier '$primary' - moving it there"
		go_primary
	fi
else
	go_primary
fi

while true; do
	# Interruptible sleep: SIGTERM and SIGUSR1 land in ~0s instead of up to the interval.
	sleep "$BIN_CHECK_INTERVAL" &
	wait $! || true

	trim_logs

	# Crash recovery
	if [[ -z "$server_pid" ]] || ! kill -0 "$server_pid" 2>/dev/null; then
		crash_count=$((crash_count + 1))
		[[ -n "$active_tier" ]] || active_tier=$(primary_tier)
		log "Server is not running, restarting tier '$active_tier' in ${crash_backoff}s (attempt $crash_count)"
		sleep "$crash_backoff"
		crash_backoff=$((crash_backoff * 2))
		((crash_backoff > 120)) && crash_backoff=120
		failed_tier="$active_tier"
		start_server "$failed_tier"
		if health_check; then
			log "Server recovered"
			crash_count=0
			crash_backoff=3
			write_status
		else
			log "Restart failed its health check"
			stop_server
			if ((crash_count >= FALLBACK_AFTER_CRASHES)) && [[ -n "$(next_tier "$failed_tier")" ]]; then
				[[ "$failed_tier" == "$(primary_tier)" ]] && reject "$(bin_of "$failed_tier")"
				crash_count=0
				crash_backoff=3
				fall_back "$failed_tier" "$(version_of "$failed_tier") keeps crashing" || true
			else
				set_state critical "tier '$failed_tier' is down; retrying (attempt $crash_count)"
			fi
		fi
		continue
	fi
	crash_count=0
	crash_backoff=3

	# Self-update: re-exec when this script changes; the new instance adopts the running server.
	self_mtime=$(mtime_of "$SELF")
	if [[ "$self_mtime" -gt "$last_self_mtime" ]]; then
		if bash -n "$SELF" 2>/dev/null; then
			log "Daemon script changed - re-execing with the new code (server stays up)"
			write_status
			exec bash "$SELF"
		else
			log "Daemon script changed but failed its syntax check - keeping the current code"
			last_self_mtime=$self_mtime
		fi
	fi

	# A new primary build: a swap, a swap-back, the first swap that creates the tiers, or a
	# rebuild of bin/ in legacy mode.
	if [[ "$(primary_sig)" != "$last_primary_sig" ]]; then
		log "New build in tier '$(primary_tier)': $(version_of "$(primary_tier)")"
		go_primary
		continue
	fi

	if ((probation_until > 0)); then
		probation_tick || true
	fi
	write_status
done
