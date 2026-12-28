#!/usr/bin/env bash
# Side-by-side test of a candidate CLIProxyAPI build, before it is promoted to the live tier.
#
# Runs the candidate on the first free port in 8319-8339 (never 8317 or 8318; override with
# CLIPROXYAPI_CANDIDATE_PORT) against COPIES of the live config, auth files, keys, and model
# catalog in a throwaway 0700 directory, sends a handful of real requests through it, and
# reports PASS/FAIL per check. The live hub on 8317 is never touched.
#
# The one way a side-by-side run can hurt the live hub is a token refresh: the candidate holds a
# copy of the same OAuth credentials, and a refresh rotates the refresh token, which leaves the
# live hub's copy unusable. So the run refuses to start unless every copied credential has more
# validity left than its provider's proactive refresh lead plus a margin, and afterwards checks
# that no copied token file changed. Leads mirror sdk/auth/*.go RefreshLead() at v8.1.35.
#
# Usage: candidate-test.sh [candidate-binary]   (default: $VENDOR_DIR/bin/cli-proxy-api)
# Costs a few tiny requests against the pooled Claude account (Haiku, plus one each on Opus 5.5,
# Opus 5.6 and Sonnet 5.6).

set -uo pipefail

VENDOR_DIR="${CLIPROXYAPI_VENDOR_DIR:-$HOME/vendor/cliproxyapi}"
CANDIDATE="${1:-$VENDOR_DIR/bin/cli-proxy-api}"
RUNTIME_DIR="${CLIPROXYAPI_HOME:-$HOME/.cli-proxy-api}"
MARGIN_MIN="${CLIPROXYAPI_CANDIDATE_MARGIN_MIN:-30}"
# 8317 is the live hub; 8318 is fire's local Qwen4 llama-server (qwen4-local), which other tools
# depend on. Neither may be used even when free, so a stopped service is never shadowed.
RESERVED_PORTS=" 8317 8318 "
FIRST_PORT=8319
LAST_PORT=8339

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "PASS $1${2:+ - $2}"; }
bad() { fail=$((fail + 1)); echo "FAIL $1${2:+ - $2}"; }
info() { echo "INFO $1${2:+ - $2}"; }

port_busy() { lsof -tiTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1; }
if [[ -n "${CLIPROXYAPI_CANDIDATE_PORT:-}" ]]; then
	PORT="$CLIPROXYAPI_CANDIDATE_PORT"
	if [[ "$RESERVED_PORTS" == *" $PORT "* ]]; then
		echo "candidate-test: port $PORT is reserved (live hub or local model server); pick another"
		exit 2
	fi
	if port_busy "$PORT"; then
		echo "candidate-test: port $PORT (CLIPROXYAPI_CANDIDATE_PORT) is already in use"
		exit 2
	fi
else
	PORT=""
	for p in $(seq "$FIRST_PORT" "$LAST_PORT"); do
		port_busy "$p" || { PORT="$p"; break; }
	done
	if [[ -z "$PORT" ]]; then
		echo "candidate-test: no free port in $FIRST_PORT-$LAST_PORT"
		exit 2
	fi
fi
BASE="http://127.0.0.1:$PORT"
echo "candidate-test: using port $PORT"

if [[ ! -x "$CANDIDATE" ]]; then
	echo "candidate-test: no executable at $CANDIDATE"
	exit 2
fi
# Checksummed before and after: `mise run swap` only promotes a binary whose checksum passed.
candidate_sha=$(shasum -a 256 "$CANDIDATE" | cut -d' ' -f1)
for f in config.yaml management-key.txt client-key.txt; do
	if [[ ! -f "$RUNTIME_DIR/$f" ]]; then
		echo "candidate-test: missing $RUNTIME_DIR/$f"
		exit 2
	fi
done

# ── Token guard ─────────────────────────────────────────────────────────────
# Credential files are the JSON files in the auth dir that carry a "type" field.
auth_files=$(python3 - "$RUNTIME_DIR" "$MARGIN_MIN" <<'PY'
import datetime as dt, glob, json, os, sys
runtime, margin = sys.argv[1], int(sys.argv[2])
# Proactive refresh lead per provider, in minutes (sdk/auth/*.go RefreshLead at v8.1.35).
leads = {"claude": 240, "codex": 96 * 60, "antigravity": 30, "kimi": 5, "google-ultra": 15}
now = dt.datetime.now(dt.timezone.utc)
refuse = []
for path in sorted(glob.glob(os.path.join(runtime, "*.json"))):
    try:
        d = json.load(open(path))
    except Exception:
        continue
    if not isinstance(d, dict) or "type" not in d:
        continue
    kind = d.get("type")
    print("FILE", os.path.basename(path))
    if d.get("disabled"):
        continue
    if kind not in leads:
        refuse.append(f"{os.path.basename(path)}: no known refresh lead for type {kind!r}")
        continue
    exp = d.get("expired") or d.get("expires_at")
    if not exp:
        refuse.append(f"{os.path.basename(path)}: no expiry field")
        continue
    try:
        when = dt.datetime.fromisoformat(str(exp).replace("Z", "+00:00"))
    except ValueError:
        refuse.append(f"{os.path.basename(path)}: unreadable expiry {exp!r}")
        continue
    left = (when - now).total_seconds() / 60
    need = leads[kind] + margin
    status = "ok" if left >= need else "TOO SOON"
    print("TOKEN", f"{os.path.basename(path)} ({kind}): {left / 60:.1f}h left, needs {need / 60:.1f}h - {status}")
    if left < need:
        refuse.append(f"{os.path.basename(path)}: {left:.0f} min left, candidate would refresh it (needs {need} min)")
for r in refuse:
    print("REFUSE", r)
PY
)
creds=()
while IFS= read -r line; do
	case "$line" in
	FILE\ *) creds+=("${line#FILE }") ;;
	TOKEN\ *) info "token" "${line#TOKEN }" ;;
	REFUSE\ *)
		echo "candidate-test: refusing to start - ${line#REFUSE }"
		echo "Wait for the live hub's next refresh, then rerun."
		exit 3
		;;
	esac
done <<<"$auth_files"
if ((${#creds[@]} == 0)); then
	echo "candidate-test: no credential files in $RUNTIME_DIR"
	exit 2
fi

# ── Throwaway runtime ──────────────────────────────────────────────────────
umask 077
WORK=$(mktemp -d "$RUNTIME_DIR/candidate.XXXXXX") || exit 2
server_pid=""
cleanup() {
	if [[ -n "$server_pid" ]] && kill -0 "$server_pid" 2>/dev/null; then
		kill -9 "$server_pid" 2>/dev/null || true
	fi
	if [[ "${CLIPROXYAPI_CANDIDATE_KEEP:-0}" == 1 ]]; then
		echo "kept $WORK (holds copies of secrets; delete it when done)"
	else
		rm -rf "$WORK"
	fi
}
trap cleanup EXIT

cp "$RUNTIME_DIR/config.yaml" "$RUNTIME_DIR/management-key.txt" "$RUNTIME_DIR/client-key.txt" "$WORK/"
for c in "${creds[@]}"; do cp -p "$RUNTIME_DIR/$c" "$WORK/"; done
# The catalog is copied under a name without .json: the hub loads every *.json in the auth dir
# (walked recursively) as an account, and v8.1.x lists a catalog there as an "unknown" login.
catalog_src=$(sed -n 's/^  catalog:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' "$RUNTIME_DIR/config.yaml" | head -1)
catalog_src="${catalog_src/#\~/$HOME}"
if [[ -n "$catalog_src" && "$catalog_src" != http* && -f "$catalog_src" ]]; then
	cp "$catalog_src" "$WORK/models-catalog"
fi

if ! python3 - "$WORK" "$PORT" <<'PY'; then
import os, re, sys
work, port = sys.argv[1], sys.argv[2]
path = f"{work}/config.yaml"
text = open(path).read()
text, n_port = re.subn(r"(?m)^(  port:\s*)\d+\s*$", rf"\g<1>{port}", text, count=1)
text, n_auth = re.subn(r"(?m)^(  auth-dir:\s*).*$", rf'\g<1>"{work}"', text, count=1)
n_cat = 0
if os.path.exists(f"{work}/models-catalog"):
    text, n_cat = re.subn(r"(?m)^(  catalog:\s*).*$", rf'\g<1>"{work}/models-catalog"', text, count=1)
if n_port != 1 or n_auth != 1:
    sys.exit(f"could not rewrite server.port ({n_port}) / oauth.auth-dir ({n_auth}) in the copied config")
open(path, "w").write(text)
print(f"config copy: port {port}, auth-dir and catalog pointed at the copy ({n_cat} catalog line)")
PY
	echo "candidate-test: config rewrite failed"
	exit 2
fi
cp "$WORK/config.yaml" "$WORK/config.yaml.before"
for c in "${creds[@]}"; do shasum -a 256 "$WORK/$c"; done >"$WORK/creds.sha"

# Keys go to curl through config files, never argv (readable by any local process via ps).
mkey=$(cat "$WORK/management-key.txt")
ckey=$(cat "$WORK/client-key.txt")
printf 'header = "Authorization: Bearer %s"\n' "$mkey" >"$WORK/curl-mgmt.cfg"
printf 'header = "Authorization: Bearer %s"\n' "$ckey" >"$WORK/curl-openai.cfg"
printf 'header = "x-api-key: %s"\nheader = "anthropic-version: 2023-06-01"\n' "$ckey" >"$WORK/curl-claude.cfg"
unset mkey ckey

# ── Start ──────────────────────────────────────────────────────────────────
"$CANDIDATE" --config "$WORK/config.yaml" >"$WORK/server.log" 2>&1 &
server_pid=$!
up=""
for _ in $(seq 1 60); do
	code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 -K "$WORK/curl-mgmt.cfg" "$BASE/v0/management/auth-files" 2>/dev/null || true)
	[[ "$code" == 200 ]] && { up=1; break; }
	kill -0 "$server_pid" 2>/dev/null || break
	sleep 1
done
version=$(grep -o 'CLIProxyAPI Version: [^,]*' "$WORK/server.log" | tail -1 | sed 's/CLIProxyAPI Version: //')
if [[ -z "$up" ]]; then
	bad "boot" "management API never answered 200 on $PORT"
	tail -20 "$WORK/server.log" | sed 's/^/  log: /'
	echo "candidate-test: 0 passed, 1 failed (${version:-unknown})"
	exit 1
fi
# The port was free when picked, but something could have taken it before the candidate bound
# it; then every check below would be testing that other process instead.
owner=$(lsof -tiTCP:"$PORT" -sTCP:LISTEN 2>/dev/null | head -1)
if [[ "$owner" != "$server_pid" ]]; then
	bad "boot" "port $PORT is held by PID ${owner:-none}, not the candidate (PID $server_pid)"
	echo "candidate-test: 0 passed, 1 failed (${version:-unknown})"
	exit 1
fi
ok "boot" "${version:-unknown version} on $PORT"

# ── Checks ─────────────────────────────────────────────────────────────────
# jget FILE EXPR: evaluate a Python expression against the JSON in FILE (bound to d).
jget() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2" 2>/dev/null; }
post() { # post NAME CFG PATH BODY
	curl -s --max-time 120 -K "$WORK/$2" -H 'content-type: application/json' -o "$WORK/$1.out" -w '%{http_code}' "$BASE$3" --data-binary "$4" 2>/dev/null
}

curl -s --max-time 5 -K "$WORK/curl-mgmt.cfg" "$BASE/v0/management/auth-files" -o "$WORK/auth-files.json"
n=$(jget "$WORK/auth-files.json" 'len(d.get("files", d) if isinstance(d, dict) else d)')
if [[ "${n:-0}" -ge 1 ]]; then ok "management auth-files" "$n account(s)"; else bad "management auth-files" "no accounts listed"; fi
# Names and providers only: an entry that is not a login (a stray JSON in the auth dir) shows up here.
info "accounts" "$(jget "$WORK/auth-files.json" '"; ".join("%s [%s/%s %s]" % (e.get("name") or e.get("id"), e.get("provider"), e.get("type"), e.get("status")) for e in (d.get("files", d) if isinstance(d, dict) else d))')"
stray=$(jget "$WORK/auth-files.json" '" ".join(str(e.get("name") or e.get("id")) for e in (d.get("files", d) if isinstance(d, dict) else d) if (e.get("provider") or "unknown") == "unknown")')
if [[ -z "$stray" ]]; then ok "auth-files lists only logins"; else bad "auth-files lists only logins" "not a login: $stray (move non-auth JSON out of the auth dir)"; fi

curl -s --max-time 5 -K "$WORK/curl-mgmt.cfg" "$BASE/v0/management/inflight" -o "$WORK/inflight.json"
if [[ -n "$(jget "$WORK/inflight.json" 'd["inflight"]')" ]]; then ok "inflight gauge" "$(cat "$WORK/inflight.json")"; else bad "inflight gauge" "$(head -c 200 "$WORK/inflight.json")"; fi

curl -s --max-time 10 -K "$WORK/curl-openai.cfg" "$BASE/v1/models" -o "$WORK/models.json"
for m in claude-haiku-5-5 claude-opus-5-5 claude-opus-5-6 claude-sonnet-5-6 transcriber; do
	if [[ "$(jget "$WORK/models.json" "'$m' in [x['id'] for x in d['data']]")" == True ]]; then ok "model listed: $m"; else bad "model listed: $m"; fi
done

say_ok='"messages":[{"role":"user","content":"Reply with exactly the word OK and nothing else."}]'
code=$(post msg curl-claude.cfg /v1/messages "{\"model\":\"claude-haiku-5-5\",\"max_tokens\":16,$say_ok}")
txt=$(jget "$WORK/msg.out" '"".join(b.get("text","") for b in d["content"])')
if [[ "$code" == 200 && "$txt" == *OK* ]]; then ok "messages non-stream (haiku 5.5)"; else bad "messages non-stream (haiku 5.5)" "HTTP $code $(head -c 200 "$WORK/msg.out")"; fi

code=$(post stream curl-claude.cfg /v1/messages "{\"model\":\"claude-haiku-5-5\",\"max_tokens\":16,\"stream\":true,$say_ok}")
if [[ "$code" == 200 ]] && grep -q 'message_stop' "$WORK/stream.out" && grep -q 'text_delta' "$WORK/stream.out"; then ok "messages stream (haiku 5.5)"; else bad "messages stream (haiku 5.5)" "HTTP $code"; fi

# Needs a prompt worth thinking about: Opus 5.5 skips thinking on trivial arithmetic even with a
# budget set, on the old base as well, so "17*23" read as a failure that was not one.
code=$(post think curl-claude.cfg /v1/messages "{\"model\":\"claude-opus-5-5\",\"max_tokens\":4096,\"thinking\":{\"type\":\"enabled\",\"budget_tokens\":2048},\"messages\":[{\"role\":\"user\",\"content\":\"How many prime numbers are there between 1000 and 1100? Work it out carefully, then give only the count.\"}]}")
kinds=$(jget "$WORK/think.out" '",".join(b["type"] for b in d["content"])')
if [[ "$code" == 200 && "$kinds" == *thinking* ]]; then ok "thinking (opus 5.5)" "blocks: $kinds"; else bad "thinking (opus 5.5)" "HTTP $code blocks: ${kinds:-none} $(head -c 200 "$WORK/think.out")"; fi

code=$(post tr curl-claude.cfg /v1/messages "{\"model\":\"transcriber\",\"max_tokens\":64,$say_ok}")
kinds=$(jget "$WORK/tr.out" '",".join(b["type"] for b in d["content"])')
model=$(jget "$WORK/tr.out" 'd.get("model")')
if [[ "$code" == 200 && "$kinds" != *thinking* && -n "$kinds" ]]; then ok "transcriber alias" "model=$model blocks=$kinds"; else bad "transcriber alias" "HTTP $code blocks=${kinds:-none} $(head -c 200 "$WORK/tr.out")"; fi

for m in claude-opus-5-6 claude-sonnet-5-6; do
	code=$(post "$m" curl-claude.cfg /v1/messages "{\"model\":\"$m\",\"max_tokens\":64,$say_ok}")
	txt=$(jget "$WORK/$m.out" '"".join(b.get("text","") for b in d["content"])')
	if [[ "$code" == 200 && "$txt" == *OK* ]]; then ok "catalog override model: $m"; else bad "catalog override model: $m" "HTTP $code $(head -c 200 "$WORK/$m.out")"; fi
done

tool='{"name":"get_weather","description":"Get the weather for a city","input_schema":{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}}'
code=$(post tool curl-claude.cfg /v1/messages "{\"model\":\"claude-haiku-5-5\",\"max_tokens\":128,\"tools\":[$tool],\"tool_choice\":{\"type\":\"tool\",\"name\":\"get_weather\"},\"messages\":[{\"role\":\"user\",\"content\":\"Weather in Paris?\"}]}")
use=$(jget "$WORK/tool.out" '[b["input"] for b in d["content"] if b["type"]=="tool_use"][0]')
if [[ "$code" == 200 && "$use" == *Paris* ]]; then ok "tool use, Claude surface" "$use"; else bad "tool use, Claude surface" "HTTP $code $(head -c 200 "$WORK/tool.out")"; fi

otool='{"type":"function","function":{"name":"get_weather","description":"Get the weather for a city","parameters":{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}}}'
code=$(post otool curl-openai.cfg /v1/chat/completions "{\"model\":\"claude-haiku-5-5\",\"max_tokens\":128,\"tools\":[$otool],\"tool_choice\":{\"type\":\"function\",\"function\":{\"name\":\"get_weather\"}},\"messages\":[{\"role\":\"user\",\"content\":\"Weather in Paris?\"}]}")
call=$(jget "$WORK/otool.out" 'd["choices"][0]["message"]["tool_calls"][0]["function"]["arguments"]')
if [[ "$code" == 200 && "$call" == *Paris* ]]; then ok "tool use, OpenAI chat surface" "$call"; else bad "tool use, OpenAI chat surface" "HTTP $code $(head -c 200 "$WORK/otool.out")"; fi

# ── Stop and post-checks ───────────────────────────────────────────────────
kill "$server_pid" 2>/dev/null
stopped=""
for _ in $(seq 1 600); do
	kill -0 "$server_pid" 2>/dev/null || { stopped=1; break; }
	sleep 0.25
done
if [[ -n "$stopped" ]]; then ok "graceful stop"; else bad "graceful stop" "still running 150s after SIGTERM"; fi
server_pid=""

if shasum -a 256 -c "$WORK/creds.sha" >/dev/null 2>&1; then ok "credentials untouched" "no token refresh happened"; else bad "credentials untouched" "a copied token file changed - the candidate refreshed it; check the live hub's token"; fi
# static/ holds the management web panel the server downloads; it is public HTML, not a secret.
loose=$(find "$WORK" -type f -perm +044 -not -path "$WORK/static/*" 2>/dev/null | sed "s|$WORK/||" | tr '\n' ' ')
if [[ -z "$loose" ]]; then ok "file modes" "every secret-bearing file in the candidate runtime is 0600"; else bad "file modes" "group/world-readable: $loose"; fi
if cmp -s "$WORK/config.yaml" "$WORK/config.yaml.before"; then
	info "config" "the candidate left config.yaml unchanged"
else
	# Key names only: values can be secrets.
	changed=$(diff "$WORK/config.yaml.before" "$WORK/config.yaml" | sed -n 's/^[<>] *\([A-Za-z0-9_-]*\):.*/\1/p' | sort -u | tr '\n' ' ')
	info "config" "the candidate rewrote config.yaml; keys on changed lines: ${changed:-<none named>}"
fi
errs=$(grep -ciE 'panic|level=error|\[error\]' "$WORK/server.log" || true)
info "server log" "${errs:-0} error/panic line(s)"
if [[ "${errs:-0}" -gt 0 ]]; then grep -iE 'panic|level=error|\[error\]' "$WORK/server.log" | tail -5 | cut -c1-240 | sed 's/^/  log: /'; fi

if [[ "$(shasum -a 256 "$CANDIDATE" | cut -d' ' -f1)" != "$candidate_sha" ]]; then
	bad "candidate unchanged" "$CANDIDATE changed while it was being tested"
fi
echo "candidate-test: $pass passed, $fail failed (${version:-unknown})"
if ((fail == 0)); then
	echo "$candidate_sha ${version:-unknown} $(date -u '+%Y-%m-%dT%H:%M:%SZ') $CANDIDATE" >>"$RUNTIME_DIR/candidate-passes"
	echo "recorded sha256 $candidate_sha as tested; 'mise run swap' will accept it"
fi
((fail == 0))
