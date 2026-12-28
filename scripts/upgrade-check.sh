#!/usr/bin/env bash
# Weekly upgrade check for the hub: find a newer upstream tag, build it, test it side by side,
# and promote it when it passes. Prints progress, and as its LAST line one summary starting
# with "hub-upgrade:" (the scheduled run forwards that line to the supervisor thread).
#
#   1. fetch tags; stop when the pin is already the newest tag
#   2. `mise run check-upstream`; stop on an overlay conflict (that needs a hand merge)
#   3. `mise run upgrade` (re-overlay, move the pin, rebuild local, build a candidate in bin/)
#   4. scripts/candidate-test.sh on the first free port from :8319; a token about to refresh defers the run
#   5. wait for a quiet hub (no in-flight requests for CLIPROXYAPI_QUIET_SECS, at most
#      CLIPROXYAPI_QUIET_MAX), install the daemon script, swap, and follow the daemon through
#      probation
#   6. push the overlays and local to the fork
#
# Step 5 only runs once tiers exist (the first swap is done by hand, with approval) and
# CLIPROXYAPI_AUTO_SWAP is not 0; otherwise the run stops after a passing test.
# Run from the development checkout, which has no live role once the tiers exist.

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUNTIME_DIR="${CLIPROXYAPI_HOME:-$HOME/.cli-proxy-api}"
DIST="$RUNTIME_DIR/dist"
PORT="${CLIPROXYAPI_PORT:-8317}"
QUIET_SECS="${CLIPROXYAPI_QUIET_SECS:-120}"
QUIET_MAX="${CLIPROXYAPI_QUIET_MAX:-7200}"
FOLLOW_MAX="${CLIPROXYAPI_FOLLOW_MAX:-2700}"
export MISE_TRUSTED_CONFIG_PATHS="$REPO${MISE_TRUSTED_CONFIG_PATHS:+:$MISE_TRUSTED_CONFIG_PATHS}"
# Unattended: a passphrase or host-key prompt, or a stalled connection, must fail the push
# instead of hanging the run.
export GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4}"

cd "$REPO" || exit 1
summary() {
	echo "hub-upgrade: $*"
	exit 0
}

base=$(sed -n 's/^CLIPROXYAPI_BASE = "\(.*\)"$/\1/p' .mise.toml)
git fetch origin --tags --quiet || summary "could not fetch upstream tags; nothing changed (still $base)"
target=$(git tag -l 'v*' --sort=-v:refname | head -1)
if [[ -z "$target" || "$target" == "$base" ]] || git merge-base --is-ancestor "$target" "$base"; then
	summary "$base is the newest release; nothing to do"
fi
behind=$(git rev-list --count "$base".."$target")

if ! git diff --quiet || ! git diff --cached --quiet; then
	summary "$target is out ($behind commits), but $REPO has uncommitted changes; skipped"
fi
# Without tiers a legacy-mode daemon serves bin/ straight from its checkout, so building here
# would put the candidate live before it is tested.
if [[ ! -x "$DIST/current/cli-proxy-api" ]]; then
	live_pid=$(lsof -tiTCP:"$PORT" -sTCP:LISTEN 2>/dev/null | head -1 || true)
	if [[ -n "$live_pid" && "$(ps -p "$live_pid" -o command= 2>/dev/null)" == "$REPO/bin/"* ]]; then
		summary "$target is out ($behind commits), but the live hub runs $REPO/bin with no tiers yet, so a build here would go live untested; skipped"
	fi
fi
git checkout -q overlay/dev-infra || summary "$target is out, but overlay/dev-infra could not be checked out; skipped"
if ! mise run check-upstream; then
	summary "$target is out ($behind commits), but an overlay conflicts with it; needs a hand merge (see check-upstream)"
fi
if ! mise run upgrade; then
	summary "$target is out, but 'mise run upgrade' failed; overlays may have moved, check $REPO"
fi
git checkout -q overlay/dev-infra

bash scripts/candidate-test.sh "$REPO/bin/cli-proxy-api"
rc=$?
if ((rc == 3)); then
	summary "$target built, test deferred: the pooled token is inside its refresh window; rerun 'mise run upgrade-check' later"
elif ((rc != 0)); then
	summary "$target built but FAILED candidate-test; not promoted (live stays on the previous build)"
fi

if [[ ! -x "$DIST/current/cli-proxy-api" ]]; then
	summary "$target built and passed candidate-test; no tiers yet, so it waits for the first swap by hand"
fi
if [[ "${CLIPROXYAPI_AUTO_SWAP:-1}" == 0 ]]; then
	summary "$target built and passed candidate-test; auto-swap is off, run 'mise run swap' to promote it"
fi

key=$(cat "$RUNTIME_DIR/management-key.txt" 2>/dev/null || true)
inflight() {
	printf 'header = "Authorization: Bearer %s"\n' "$key" |
		curl -s --max-time 3 -K - "http://127.0.0.1:$PORT/v0/management/inflight" 2>/dev/null |
		sed -n 's/.*"inflight":\([0-9][0-9]*\).*/\1/p'
}
quiet_since=""
started=$SECONDS
while :; do
	n=$(inflight)
	if [[ "$n" == 0 ]]; then
		[[ -n "$quiet_since" ]] || quiet_since=$SECONDS
		((SECONDS - quiet_since >= QUIET_SECS)) && break
	else
		quiet_since=""
	fi
	if ((SECONDS - started >= QUIET_MAX)); then
		summary "$target passed candidate-test, but the hub was never quiet for ${QUIET_SECS}s in $((QUIET_MAX / 60)) min; not promoted, rerun later"
	fi
	sleep 15
done

before=$(head -1 "$DIST/current/build-info" 2>/dev/null | sed 's/CLIProxyAPI Version: \([^,]*\).*/\1/')
bash scripts/tiers.sh install-daemon scripts/daemon.sh
bash scripts/tiers.sh swap "$REPO/bin/cli-proxy-api" || summary "$target passed candidate-test, but the swap failed; live unchanged"

# Follow the daemon: it restarts onto the build, then holds it on probation.
swapped_at=$(date +%s)
outcome=""
while ((SECONDS - started < QUIET_MAX + FOLLOW_MAX)); do
	sleep 15
	status=$(cat "$RUNTIME_DIR/daemon.status" 2>/dev/null || true)
	updated=$(printf '%s' "$status" | sed -n 's/.*"updated_at": "\([^"]*\)".*/\1/p')
	updated_epoch=$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$updated" +%s 2>/dev/null || echo 0)
	((updated_epoch >= swapped_at)) || continue
	state=$(printf '%s' "$status" | sed -n 's/.*"state": "\([a-z]*\)".*/\1/p')
	version=$(printf '%s' "$status" | sed -n 's/.*"version": "CLIProxyAPI Version: \([^,"]*\).*/\1/p')
	case "$state" in
	healthy) [[ "$version" == "$target" ]] && { outcome=healthy; break; } ;;
	fallback | critical) outcome="$state"; break ;;
	esac
done

pushed="pushed"
for b in $(git branch --list 'overlay/*' --format='%(refname:short)'); do
	git push -q fork "$b" || pushed="push FAILED for $b"
done
git push -q --force-with-lease fork local || pushed="push FAILED for local"

case "$outcome" in
healthy) summary "upgraded ${before:-?} -> $target; passed candidate-test and probation; branches $pushed" ;;
fallback) summary "swapped to $target but it FAILED probation; the daemon fell back ($(sed -n 's/.*"message": "\(.*\)".*/\1/p' "$RUNTIME_DIR/daemon.status")); branches $pushed" ;;
critical) summary "swapped to $target and the hub is DOWN (no healthy tier); check 'mise run daemon-status' now" ;;
*) summary "swapped to $target; the daemon has not reported a result within $((FOLLOW_MAX / 60)) min; check 'mise run daemon-status'" ;;
esac
