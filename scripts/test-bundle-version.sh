#!/bin/bash
# Tests scripts/lib/bundle.sh (read_version, write_info_plist) without building Swift.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=lib/bundle.sh
source scripts/lib/bundle.sh

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0

check() { # check <name> <expected> <actual>
    if [ "$2" = "$3" ]; then
        echo "ok   $1"
    else
        echo "FAIL $1: expected '$2', got '$3'"
        failures=$((failures + 1))
    fi
}

# write_info_plist: version and build number land in the plist.
mkdir -p "$tmp/app/Contents"
write_info_plist "$tmp/app" 0.1.0 42
plist="$tmp/app/Contents/Info.plist"
check "plist lints" "$plist: OK" "$(plutil -lint "$plist")"
check "short version" 0.1.0 "$(plutil -extract CFBundleShortVersionString raw "$plist")"
check "build number" 42 "$(plutil -extract CFBundleVersion raw "$plist")"
check "identifier" io.github.arshev.dustpan "$(plutil -extract CFBundleIdentifier raw "$plist")"
check "icon file" AppIcon "$(plutil -extract CFBundleIconFile raw "$plist" 2>&1)"

# read_version: valid inputs (trailing space or newline is fine).
printf '0.1.0\n' > "$tmp/v"
check "read plain" 0.1.0 "$(read_version "$tmp/v")"
printf '1.22.333  \n\n' > "$tmp/v"
check "read trailing whitespace" 1.22.333 "$(read_version "$tmp/v")"

# read_version: invalid inputs exit 1 with the message.
expect_invalid() { # expect_invalid <name> <file content>
    printf '%s' "$2" > "$tmp/v"
    local out status=0
    out=$(read_version "$tmp/v" 2>&1) || status=$?
    check "$1 status" 1 "$status"
    check "$1 message" "VERSION must be MAJOR.MINOR.PATCH" "$out"
}
expect_invalid "two parts" "0.1"
expect_invalid "v prefix" "v0.1.0"
expect_invalid "empty" ""
expect_invalid "four parts" "0.1.0.1"

if [ "$failures" -ne 0 ]; then
    echo "$failures check(s) failed"
    exit 1
fi
echo "All checks passed"
