#!/bin/bash
# Line-coverage gate. Run `swift test --enable-code-coverage` first (CI does; locally pass --run-tests to do it here).
# Prints a per-file table, enforces the thresholds below and writes build/coverage/coverage.json, a shields.io
# endpoint document with the whole-project figure. Exit 1: below threshold. Exit 2: cannot measure.
set -euo pipefail
cd "$(dirname "$0")/.."

readonly CORE_MIN=95    # percent of lines, Sources/DustpanCore
readonly TOTAL_MIN=85   # percent of lines, Sources/DustpanCore + Sources/Dustpan

if [[ "${1:-}" == "--run-tests" ]]; then
    swift test --enable-code-coverage
fi

fail() { echo "coverage: $*" >&2; exit 2; }

codecov_json=$(swift test --show-codecov-path)
profdata="$(dirname "$codecov_json")/default.profdata"
[[ -f "$profdata" ]] || fail "no profile data at $profdata (run swift test --enable-code-coverage)"

bin_path=$(swift build --show-bin-path)
objects=()
for binary in "$bin_path"/*.xctest/Contents/MacOS/*; do
    [[ -f "$binary" ]] && objects+=(-object "$binary")
done
[[ ${#objects[@]} -gt 0 ]] || fail "no test binaries under $bin_path"

ignore='(\.build|/Tests)/'
xcrun llvm-cov report -instr-profile "$profdata" "${objects[@]}" -ignore-filename-regex="$ignore" \
    || fail "llvm-cov report failed"

summary=$(mktemp)
trap 'rm -f "$summary"' EXIT
xcrun llvm-cov export -summary-only -instr-profile "$profdata" "${objects[@]}" \
    -ignore-filename-regex="$ignore" > "$summary" || fail "llvm-cov export failed"

mkdir -p build/coverage
root=$(pwd -P)
# python exits 1 for "below threshold" and 2 for "cannot measure"; any other status (a crash) is also 2.
status=0
python3 -I - "$summary" "$root" "$CORE_MIN" "$TOTAL_MIN" build/coverage/coverage.json <<'PY' || status=$?
import json, sys

summary_path, root, core_min, total_min, out_path = sys.argv[1:]
core_min, total_min = float(core_min), float(total_min)
try:
    with open(summary_path) as f:
        files = json.load(f)["data"][0]["files"]
except (OSError, ValueError, KeyError, IndexError) as error:
    print(f"coverage: unreadable llvm-cov summary: {error}", file=sys.stderr)
    sys.exit(2)

def pct(prefix):
    covered = count = 0
    for entry in files:
        if entry["filename"].startswith(prefix):
            covered += entry["summary"]["lines"]["covered"]
            count += entry["summary"]["lines"]["count"]
    if count == 0:
        print(f"coverage: no files under {prefix}", file=sys.stderr)
        sys.exit(2)
    return 100.0 * covered / count

core = pct(root + "/Sources/DustpanCore/")
total = pct(root + "/Sources/")
color = ("brightgreen" if total >= 90 else "green" if total >= 80 else
         "yellowgreen" if total >= 70 else "yellow" if total >= 60 else "red")
with open(out_path, "w") as f:
    json.dump({"schemaVersion": 1, "label": "coverage",
               "message": f"{int(total)}%", "color": color}, f)
    f.write("\n")

print(f"DustpanCore lines: {core:.2f}% (min {core_min:g}%)")
print(f"Total lines:       {total:.2f}% (min {total_min:g}%)")
bad = []
if core < core_min: bad.append("DustpanCore")
if total < total_min: bad.append("total")
if bad:
    print("coverage: below threshold: " + ", ".join(bad), file=sys.stderr)
    sys.exit(1)
PY
case $status in
    0 | 1) exit "$status" ;;
    *) fail "could not compute coverage (python3 status $status)" ;;
esac
