#!/bin/bash
# Test stub used by scripts/test-release.sh. Symlink it under the name of the program it replaces.
# Every call appends "<name> <args…>" to $STUB_LOG, then answers from $STUB_DIR, most specific file first:
#   <name>_<arg1>_<arg2>.*, then <name>_<arg1>.*, then <name>.*
# For the first key that has any file:
#   .real   — path of a real program: the call is passed through to it (used for git);
#   .out    — printed to stdout;
#   .status — exit code (default 0).
# No file at all: prints nothing and exits 0.
set -euo pipefail

name=$(basename "$0")
args="$*"
echo "$name${args:+ $args}" >> "$STUB_LOG"

keys=()
if [[ $# -ge 2 ]]; then keys+=("${name}_$1_$2"); fi
if [[ $# -ge 1 ]]; then keys+=("${name}_$1"); fi
keys+=("$name")

for key in "${keys[@]}"; do
    base="$STUB_DIR/$key"
    if [[ -f "$base.real" ]]; then
        exec "$(cat "$base.real")" "$@"
    fi
    if [[ -f "$base.out" || -f "$base.status" ]]; then
        if [[ -f "$base.out" ]]; then cat "$base.out"; fi
        if [[ -f "$base.status" ]]; then exit "$(cat "$base.status")"; fi
        exit 0
    fi
done
exit 0
