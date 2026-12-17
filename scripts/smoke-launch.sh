#!/bin/bash
# Launches build/dustpan.app's binary against an empty roots dir, checks the process is still alive after a
# generous wait, then terminates exactly that PID. Build the app first with scripts/bundle-app.sh.
# Only checks "did not crash on startup"; never a timing assertion.
set -euo pipefail
cd "$(dirname "$0")/.."

readonly WAIT_SECONDS=${SMOKE_WAIT_SECONDS:-8}
readonly STOP_TIMEOUT=${SMOKE_STOP_TIMEOUT:-20}
binary=build/dustpan.app/Contents/MacOS/Dustpan
[[ -x "$binary" ]] || { echo "smoke-launch: $binary missing; run scripts/bundle-app.sh" >&2; exit 2; }

roots=$(mktemp -d)
pid=""
cleanup() {
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then kill -KILL "$pid" 2>/dev/null || true; fi
    rm -rf "$roots"
}
trap cleanup EXIT

# -checkForUpdates '<false/>' (argument domain, plist syntax) keeps the smoke run off the network and out of the
# real defaults; a plain NO would be a string and fall back to the default (on).
DUSTPAN_ROOTS="$roots" "$binary" -checkForUpdates '<false/>' >/dev/null 2>&1 &
pid=$!

sleep "$WAIT_SECONDS"
if ! kill -0 "$pid" 2>/dev/null; then
    wait "$pid" || status=$?
    echo "smoke-launch: process exited during startup (status ${status:-0})" >&2
    pid=""
    exit 1
fi
echo "smoke-launch: pid $pid alive after ${WAIT_SECONDS}s"

kill -TERM "$pid"
for ((i = 0; i < STOP_TIMEOUT; i++)); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
done
if kill -0 "$pid" 2>/dev/null; then
    echo "smoke-launch: pid $pid did not exit after SIGTERM" >&2
    exit 1
fi
wait "$pid" 2>/dev/null || true
pid=""
echo "smoke-launch: ok"
