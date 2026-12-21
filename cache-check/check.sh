#!/usr/bin/env bash
# Checks a Caddy build's HTTP cache against what news-backend relies on: stale-if-error serves the
# last body while the backend fails, a revalidation is sent once and intact, and requests coalesced
# onto a failing one get its error rather than an empty 200. It runs the build with the Caddyfile's
# own global `cache` block in front of a stub backend that counts requests (stub_backend.py).
#
# Usage: cache-check/check.sh ./caddy     (needs bash, curl, python3; ports 19080 and 19081 free)
# Exits non-zero on any failed check. A stock Souin/Otter build fails the stale and coalescing ones.
set -euo pipefail

caddy=$(realpath "$1")
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
caddy_port=19080
backend_port=19081
failures=0
backend_pid=""
caddy_pid=""

cleanup() {
  local pid
  for pid in "$caddy_pid" "$backend_pid"; do
    if [[ -n $pid ]]; then kill "$pid" 2>/dev/null || true; fi
  done
  rm -rf "$work"
}
trap cleanup EXIT

{
  printf '{\n\tadmin off\n\tauto_https off\n'
  awk '/^\tcache \{/ { inside = 1 } inside { print } inside && /^\t\}$/ { exit }' "$here/../Caddyfile"
  printf '}\nhttp://127.0.0.1:%s {\n\tcache\n\treverse_proxy 127.0.0.1:%s\n}\n' "$caddy_port" "$backend_port"
} > "$work/Caddyfile"
grep -q 'stale 1h' "$work/Caddyfile" || { echo "no cache block with 'stale 1h' read from the Caddyfile" >&2; exit 2; }

state() { printf '%s\n%s\n' "$1" "$2" > "$work/state"; }

start_backend() {
  python3 -I "$here/stub_backend.py" "$work/state" "$backend_port" & backend_pid=$!
  until curl -s -o /dev/null "http://127.0.0.1:$backend_port/hits"; do sleep 0.1; done
}

stop_backend() { kill "$backend_pid"; wait "$backend_pid" 2>/dev/null || true; backend_pid=""; }

# One request: "<status> <hit>", the hit being the body's request count, "empty" or "invalid".
fetch() {
  local status
  status=$(curl -s -D "$work/headers" -o "$work/body" -w '%{http_code}' "http://127.0.0.1:$caddy_port$1")
  echo "$status $(body_hit "$work/body")"
}

body_hit() {
  python3 -I -c '
import json, sys
raw = open(sys.argv[1], "rb").read()
if not raw:
    print("empty")
else:
    try:
        print(json.loads(raw)["hit"])
    except Exception:
        print("invalid")' "$1"
}

backend_hits() {
  curl -s "http://127.0.0.1:$backend_port/hits" | python3 -I -c 'import json, sys; print(json.load(sys.stdin).get(sys.argv[1], 0))' "$1"
}

# 30 concurrent requests: their outcomes counted, each "<status> json|empty|invalid", e.g. "30x 200 json".
burst() {
  local pids=() i
  for i in $(seq 30); do
    curl -s -o "$work/burst.$i" -w '%{http_code}' "http://127.0.0.1:$caddy_port$1" > "$work/status.$i" & pids+=($!)
  done
  wait "${pids[@]}"
  for i in $(seq 30); do echo "$(cat "$work/status.$i") $(body_hit "$work/burst.$i" | sed 's/^[0-9]*$/json/')"; done \
    | sort | uniq -c | awk '{ printf "%s%sx %s %s", (NR > 1 ? ", " : ""), $1, $2, $3 }'
  rm -f "$work"/burst.* "$work"/status.*
}

check() {
  if [[ $2 == "$3" ]]; then
    echo "ok    $1"
  else
    echo "FAIL  $1: expected '$2', got '$3'"
    failures=$((failures + 1))
  fi
}

expire() { sleep 3; }

state "max-age=2, public" 200
start_backend
"$caddy" run --config "$work/Caddyfile" --adapter caddyfile > "$work/caddy.log" 2>&1 & caddy_pid=$!
until curl -s -o /dev/null "http://127.0.0.1:$caddy_port/ready"; do sleep 0.1; done

stale="max-age=2, public, stale-if-error=60"

echo "With stale-if-error:"
state "$stale" 200
check "a miss is fetched and stored" "200 1" "$(fetch /a)"
check "a fresh key is served from the cache" "200 1" "$(fetch /a)"
expire
check "an expired key is revalidated once, its body intact" "200 2" "$(fetch /a)"
check "  ...with one backend request" "2" "$(backend_hits /a)"
check "  ...and one Cache-Control header" "1" "$(grep -ci '^cache-control' "$work/headers")"
expire
state "$stale" 503
check "an expired key is served stale while the backend answers 503" "200 2" "$(fetch /a)"
expire
stop_backend
check "an expired key is served stale while the backend is down" "200 2" "$(fetch /a)"
start_backend

state "$stale" 200
fetch /gone > /dev/null
expire
state "$stale" 404
check "a 404 replaces an expired key at once" "404 2" "$(fetch /gone)"

state "$stale" 200
fetch /burst > /dev/null
expire
check "a burst on an expired key gets intact bodies" "30x 200 json" "$(burst /burst)"
expire
state "$stale" 503
check "a burst on an expired key is served stale while the backend answers 503" "30x 200 json" "$(burst /burst)"

echo "Without stale-if-error:"
state "max-age=2, public" 200
fetch /b > /dev/null
expire
check "an expired key is fetched afresh" "200 2" "$(fetch /b)"
expire
state "max-age=2, public" 503
check "an expired key passes a 503 on" "503 3" "$(fetch /b)"

echo "Either way:"
state "$stale" 503
check "a burst on a key never stored passes the 503 to every request" "30x 503 json" "$(burst /cold)"

if ((failures > 0)); then
  echo "$failures check(s) failed"
  exit 1
fi
echo "all checks passed"
