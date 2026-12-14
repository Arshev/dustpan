#!/bin/bash
# Fails (exit 1) and prints the offending lines when a localizable string literal in the app target does not
# pass `bundle: .module` on the same line: such a string would be looked up in the main bundle, which has no
# catalog. Covers Text, String(localized:), Label, Button, Toggle, Stepper, Section, Picker, Window, .help,
# .navigationTitle and LocalizedStringKey with a literal first argument. `Text(verbatim:)` is allowed.
# Exit 2 when the check cannot run (no sources, grep error).
set -uo pipefail
cd "$(dirname "$0")/.."

src=Sources/Dustpan
if [[ ! -d "$src" ]]; then
    echo "check-localization: $src not found" >&2
    exit 2
fi
if [[ -z "$(find "$src" -name '*.swift' -print -quit)" ]]; then
    echo "check-localization: no Swift files in $src" >&2
    exit 2
fi

pattern='(^|[^A-Za-z0-9_])(Text|Label|Button|Toggle|Stepper|Section|Picker|Window|LocalizedStringKey)\("|\.(help|navigationTitle)\("|String\(localized:'

candidates=$(grep -rnE --include='*.swift' "$pattern" "$src")
status=$?
case $status in
    0) ;;
    1) exit 0 ;;
    *) echo "check-localization: grep failed with status $status" >&2; exit 2 ;;
esac

offending=$(printf '%s\n' "$candidates" | grep -vF 'bundle: .module')
status=$?
case $status in
    0)
        echo "Localized strings without bundle: .module:"
        echo "$offending"
        exit 1
        ;;
    1) exit 0 ;;
    *) echo "check-localization: grep failed with status $status" >&2; exit 2 ;;
esac
