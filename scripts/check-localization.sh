#!/bin/bash
# Fails (exit 1) and prints the offending lines when a Text("…") or String(localized:) in the app target
# does not pass `bundle: .module` on the same line: such a string would be looked up in the wrong bundle.
set -euo pipefail
cd "$(dirname "$0")/.."

offending=$(grep -rnE --include='*.swift' 'Text\("|String\(localized:' Sources/Dustpan | grep -v 'bundle: \.module' || true)
if [[ -n "$offending" ]]; then
    echo "Localized strings without bundle: .module:"
    echo "$offending"
    exit 1
fi
