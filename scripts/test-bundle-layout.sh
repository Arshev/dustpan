#!/bin/bash
# Checks the layout of build/dustpan.app (build it first with scripts/bundle-app.sh): the space watch helper, its
# resource bundle and its launch agent plist are in place and carry the agreed values. Prints ok/FAIL lines.
set -uo pipefail
cd "$(dirname "$0")/.."

app=build/dustpan.app
helper="$app/Contents/MacOS/dustpan-space-watch"
resources="$app/Contents/Resources/dustpan_SpaceWatch.bundle"
plist="$app/Contents/Library/LaunchAgents/io.github.arshev.dustpan.space-watch.plist"
failures=0

check() { # check <name> <expected> <actual>
    if [ "$2" = "$3" ]; then
        echo "ok   $1"
    else
        echo "FAIL $1: expected '$2', got '$3'"
        failures=$((failures + 1))
    fi
}

exists() { [ -e "$1" ] && echo yes || echo no; }

check "helper exists" yes "$(exists "$helper")"
check "helper is executable" yes "$([ -x "$helper" ] && echo yes || echo no)"
archs=$(lipo -archs "$helper" 2>/dev/null | tr ' ' '\n' | sort | tr '\n' ' ')
check "helper is universal" "arm64 x86_64 " "$archs"
check "helper resource bundle exists" yes "$(exists "$resources")"
check "plist exists" yes "$(exists "$plist")"

if [ -f "$plist" ]; then
    value() { plutil -extract "$1" raw "$plist" 2>&1; }
    check "plist lints" "$plist: OK" "$(plutil -lint "$plist" 2>&1)"
    check "Label" io.github.arshev.dustpan.space-watch "$(value Label)"
    check "BundleProgram" Contents/MacOS/dustpan-space-watch "$(value BundleProgram)"
    check "StartInterval" 3600 "$(value StartInterval)"
    check "RunAtLoad" true "$(value RunAtLoad)"
    check "ProcessType" Background "$(value ProcessType)"
    check "LowPriorityIO" true "$(value LowPriorityIO)"
    check "Nice" 10 "$(value Nice)"
    if plutil -extract KeepAlive raw "$plist" >/dev/null 2>&1; then
        check "no KeepAlive" absent present
    else
        check "no KeepAlive" absent absent
    fi
fi

if [ "$failures" -ne 0 ]; then
    echo "$failures check(s) failed"
    exit 1
fi
