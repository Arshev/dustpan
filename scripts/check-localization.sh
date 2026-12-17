#!/bin/bash
# Fails (exit 1) and prints the offending lines when a localizable string literal in the app or the space watch
# helper does not pass `bundle: .module` on the same line: such a string would be looked up in the main bundle,
# which has no catalog. Covers Text, String(localized:), Label, Button, Toggle, Stepper, Section, Picker, Window, .help,
# .navigationTitle and LocalizedStringKey with a literal first argument. `Text(verbatim:)` is allowed.
# Exit 2 when the check cannot run (no sources, grep error).
set -uo pipefail
cd "$(dirname "$0")/.."

pattern='(^|[^A-Za-z0-9_])(Text|Label|Button|Toggle|Stepper|Section|Picker|Window|LocalizedStringKey)\("|\.(help|navigationTitle)\("|String\(localized:'

check_target() { # check_target <sources dir>; 0 = clean, 1 = offending lines, 2 = cannot run
    local src=$1 candidates offending status
    if [[ ! -d "$src" ]]; then
        echo "check-localization: $src not found" >&2
        return 2
    fi
    if [[ -z "$(find "$src" -name '*.swift' -print -quit)" ]]; then
        echo "check-localization: no Swift files in $src" >&2
        return 2
    fi

    candidates=$(grep -rnE --include='*.swift' "$pattern" "$src")
    status=$?
    case $status in
        0) ;;
        1) return 0 ;;
        *) echo "check-localization: grep failed with status $status" >&2; return 2 ;;
    esac

    offending=$(printf '%s\n' "$candidates" | grep -vF 'bundle: .module')
    status=$?
    case $status in
        0)
            echo "Localized strings without bundle: .module:"
            echo "$offending"
            return 1
            ;;
        1) return 0 ;;
        *) echo "check-localization: grep failed with status $status" >&2; return 2 ;;
    esac
}

result=0
for src in Sources/Dustpan Sources/SpaceWatch; do
    check_target "$src"
    status=$?
    # 2 (cannot run) outranks 1 (offending lines).
    if (( status == 2 )) || (( status == 1 && result == 0 )); then result=$status; fi
done
exit $result
