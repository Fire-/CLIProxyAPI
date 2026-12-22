#!/usr/bin/env bash
# Install (or refresh) the hub's LaunchAgent without dropping the hub.
#
# 1. Installs scripts/daemon.sh as the runtime copy the agent runs ($CLIPROXYAPI_HOME/daemon.sh).
# 2. Writes the plist generated from launchd/dev.fire.cliproxyapi.plist.
# 3. Hands the running server over: a running daemon (detached, or an earlier launchd job) gets
#    SIGUSR1 and exits without stopping its server. Daemons from before SIGUSR1 handling die on
#    the signal's default action, which skips their stop-the-server cleanup the same way.
# 4. Loads the job; the new daemon adopts the server on the port instead of restarting it.
#
# Does nothing when the job is loaded, current, and already running the runtime copy.
# CLIPROXYAPI_PLIST points at another plist (the rehearsal uses a copy with its own label).

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export CLIPROXYAPI_HOME="${CLIPROXYAPI_HOME:-$HOME/.cli-proxy-api}"
export CLIPROXYAPI_VENDOR_DIR="${CLIPROXYAPI_VENDOR_DIR:-$HOME/vendor/cliproxyapi}"
PLIST="${CLIPROXYAPI_PLIST:-$REPO/launchd/dev.fire.cliproxyapi.plist}"
PID_FILE="$CLIPROXYAPI_HOME/daemon.pid"
DOMAIN="gui/$(id -u)"

label=$(bash "$REPO/scripts/launchd.sh" render "$PLIST" | plutil -extract Label raw -o - -)

daemon_pid() {
	local pid cmd
	pid=$(cat "$PID_FILE" 2>/dev/null || true)
	[[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null || return 0
	cmd=$(ps -p "$pid" -o command= 2>/dev/null || true)
	[[ "$cmd" == *daemon.sh* ]] && echo "$pid"
	return 0
}

bash "$REPO/scripts/tiers.sh" install-daemon "$REPO/scripts/daemon.sh"
written=$(bash "$REPO/scripts/launchd.sh" write "$PLIST")
echo "$written"

old=$(daemon_pid)
if launchctl print "$DOMAIN/$label" >/dev/null 2>&1 && [[ "$written" == unchanged* && -n "$old" ]] &&
	[[ "$(ps -p "$old" -o command= 2>/dev/null)" == *"$CLIPROXYAPI_HOME/daemon.sh"* ]]; then
	echo "$label is loaded, current, and running (daemon PID $old); nothing to do"
	exit 0
fi

if [[ -n "$old" ]]; then
	echo "handing the server off from daemon PID $old"
	kill -USR1 "$old"
	for _ in $(seq 1 60); do kill -0 "$old" 2>/dev/null || break; sleep 0.25; done
	if kill -0 "$old" 2>/dev/null; then
		echo "daemon PID $old did not exit within 15s; not starting a second one" >&2
		exit 1
	fi
	[[ "$(cat "$PID_FILE" 2>/dev/null || true)" == "$old" ]] && rm -f "$PID_FILE"
fi

bash "$REPO/scripts/launchd.sh" load "$PLIST"

new=""
for _ in $(seq 1 80); do
	new=$(daemon_pid)
	[[ -n "$new" && "$new" != "$old" ]] && break
	sleep 0.25
done
if [[ -z "$new" || "$new" == "$old" ]]; then
	echo "the launchd job did not start a daemon within 20s; check $CLIPROXYAPI_HOME/daemon.log" >&2
	exit 1
fi
echo "daemon running under launchd (PID $new)"
