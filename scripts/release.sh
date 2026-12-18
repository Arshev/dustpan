#!/bin/bash
# Prepares a release: preflight checks, tests, universal build, Developer ID signature with hardened runtime,
# notarization, stapling, Gatekeeper check, build/release/dustpan-<VERSION>.zip with its .sha256, and a DRAFT
# GitHub release. It never pushes, never creates a tag and never publishes: the author reviews the draft and
# publishes it, which creates the tag v<VERSION>.
#
# Usage: scripts/release.sh [--dry-run] [--skip-tests]
#   --dry-run     ad-hoc signature (-), no notarization, no Gatekeeper check, no draft; never calls git fetch,
#                 git ls-remote, gh or security. The branch, origin and CHANGELOG checks only warn; the clean
#                 tree and VERSION checks still refuse. The zip is named dustpan-<VERSION>-dryrun.zip: a
#                 rehearsal, never upload it.
#   --skip-tests  only for debugging this script: skips the tests, still notarizes, never creates a draft.
# Exit: 0 success; 1 a preflight check or a step failed; 2 bad arguments.
#
# Secrets stay in the keychain; the script takes no password or key, only these names:
#   DUSTPAN_SIGN_IDENTITY   Developer ID Application certificate name or its 40-hex SHA-1 (required without --dry-run)
#   DUSTPAN_NOTARY_PROFILE  notarytool keychain profile name, default dustpan-notary
# External programs come from variables so that scripts/test-release.sh can substitute stubs:
#   CODESIGN, NOTARYTOOL (whole command, default "xcrun notarytool"), STAPLER (default "xcrun stapler"),
#   SPCTL, GH, LIPO, SECURITY, GIT, SWIFT; script steps TEST_CMD, BUNDLE_CMD, SMOKE_CMD.
#   STAPLE_RETRY_PAUSE (seconds between the 3 stapler attempts, default 10) is for tests.
#   A real run prints a note for each of these that is set, so a stray variable in your shell is visible.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=lib/bundle.sh
source scripts/lib/bundle.sh

usage() {
    echo "usage: scripts/release.sh [--dry-run] [--skip-tests]" >&2
    echo "  --dry-run     rehearsal: ad-hoc signature, no notarization, no draft; zip is named -dryrun, never upload it" >&2
    echo "  --skip-tests  debugging only: skips the tests, still notarizes, never creates a draft" >&2
    exit 2
}
dry_run=0
skip_tests=0
for arg in "$@"; do
    case "$arg" in
        --dry-run) dry_run=1 ;;
        --skip-tests) skip_tests=1 ;;
        *) usage ;;
    esac
done

# Each command string from a variable is split into words.
read -r -a codesign_cmd <<< "${CODESIGN:-codesign}"
read -r -a notarytool_cmd <<< "${NOTARYTOOL:-xcrun notarytool}"
read -r -a stapler_cmd <<< "${STAPLER:-xcrun stapler}"
read -r -a spctl_cmd <<< "${SPCTL:-spctl}"
read -r -a gh_cmd <<< "${GH:-gh}"
read -r -a lipo_cmd <<< "${LIPO:-lipo}"
read -r -a security_cmd <<< "${SECURITY:-security}"
read -r -a git_cmd <<< "${GIT:-git}"
read -r -a swift_cmd <<< "${SWIFT:-swift}"
read -r -a test_cmd <<< "${TEST_CMD:-run_tests}"
read -r -a bundle_cmd <<< "${BUNDLE_CMD:-scripts/bundle-app.sh}"
read -r -a smoke_cmd <<< "${SMOKE_CMD:-scripts/smoke-launch.sh}"

readonly app=build/dustpan.app
readonly binary=$app/Contents/MacOS/Dustpan
readonly out_dir=build/release
readonly notes=$out_dir/notes.md
readonly notary_profile=${DUSTPAN_NOTARY_PROFILE:-dustpan-notary}

step() { echo "▸ $*"; }
fail() { echo "release: $*" >&2; exit 1; }
warn() { echo "release: warning: $*" >&2; }
# refuse <reason>: refuses in a real release, only warns in a dry run.
refuse() { if ((dry_run)); then warn "$*"; else fail "$*"; fi; }

# changelog_section <version>: prints the body of "## <version>" up to the next "## " heading; 1 without one.
changelog_section() {
    [[ -f CHANGELOG.md ]] || return 1
    awk -v h="## $1" '
        found && /^## / { exit }
        found { print }
        $0 == h || index($0, h " ") == 1 { found = 1 }
        END { exit !found }' CHANGELOG.md
}

# The default TEST_CMD. Called under `|| fail`, where set -e is off, hence the explicit chain.
run_tests() {
    DUSTPAN_REQUIRE_POSTGRES=1 "${swift_cmd[@]}" test --enable-code-coverage \
        && scripts/check-localization.sh \
        && scripts/coverage.sh
}

# print_overrides: a real run names every program/step variable set in the environment.
print_overrides() {
    local v
    for v in CODESIGN NOTARYTOOL STAPLER SPCTL GH LIPO SECURITY GIT SWIFT TEST_CMD BUNDLE_CMD SMOKE_CMD; do
        if [[ -n "${!v:-}" ]]; then echo "note: $v is overridden"; fi
    done
}

# check_tree: the tree is clean (ignored files such as build/ do not count).
check_tree() {
    local changes
    changes=$("${git_cmd[@]}" status --porcelain) || fail "git status failed"
    [[ -z "$changes" ]] || fail "working tree is not clean; commit or remove: $(echo "$changes" | head -1)…"
}

# check_unchanged <when>: neither the tree nor HEAD changed since the preflight.
check_unchanged() {
    local now
    check_tree
    now=$("${git_cmd[@]}" rev-parse HEAD) || fail "git rev-parse HEAD failed"
    [[ "$now" == "$head" ]] || fail "HEAD changed $1 (${head:0:7} -> ${now:0:7})"
}

preflight() {
    step "Preflight"
    local branch origin tags
    if ((!dry_run)); then print_overrides; fi
    check_tree

    branch=$("${git_cmd[@]}" symbolic-ref --short -q HEAD || echo "detached HEAD")
    [[ "$branch" == main ]] || refuse "current branch is '$branch', not main"

    head=$("${git_cmd[@]}" rev-parse HEAD) || fail "git rev-parse HEAD failed"
    if ((dry_run)); then
        origin=$("${git_cmd[@]}" rev-parse -q --verify origin/main || true)
        [[ "$head" == "$origin" ]] || warn "HEAD is not the local origin/main (not fetched in a dry run)"
    else
        "${git_cmd[@]}" fetch -q origin main || fail "git fetch origin main failed"
        origin=$("${git_cmd[@]}" rev-parse -q --verify origin/main) || fail "no origin/main after git fetch"
        [[ "$head" == "$origin" ]] || fail "HEAD ${head:0:7} is not origin/main ${origin:0:7}; push or pull first"
    fi

    version=$(read_version VERSION 2>/dev/null) || fail "VERSION must be MAJOR.MINOR.PATCH"

    if ((!dry_run)); then
        local view
        command -v "${gh_cmd[0]}" >/dev/null 2>&1 || fail "gh is not installed (GH=${gh_cmd[0]})"
        if view=$("${gh_cmd[@]}" release view "v$version" 2>&1); then
            fail "GitHub release v$version already exists"
        fi
        # Any other failure (no gh login, no network) must stop here, not after notarization.
        [[ "$view" == *"release not found"* ]] || fail "gh release view failed: ${view//$'\n'/; }"
        tags=$("${git_cmd[@]}" ls-remote --tags origin "refs/tags/v$version") || fail "git ls-remote origin failed"
        [[ -z "$tags" ]] || fail "tag v$version already exists on origin"
    fi

    if ! changelog_section "$version" > "$notes"; then
        : > "$notes"
        refuse "CHANGELOG.md has no '## $version' section (the draft's notes)"
    fi

    if ((dry_run)); then
        identity=-
    else
        identity=${DUSTPAN_SIGN_IDENTITY:-}
        [[ -n "$identity" ]] || fail "DUSTPAN_SIGN_IDENTITY is not set (name of the Developer ID Application certificate)"
        local identities
        identities=$("${security_cmd[@]}" find-identity -v -p codesigning) || fail "security find-identity failed"
        if [[ "$identity" =~ ^[0-9A-Fa-f]{40}$ ]]; then
            grep -qiF "$identity" <<< "$identities" || fail "signing identity hash '$identity' not found in the keychain"
        else
            grep -qF "\"$identity\"" <<< "$identities" || fail "signing identity '$identity' not found in the keychain"
        fi
    fi
}

tests() {
    if ((skip_tests)); then
        step "Tests skipped (--skip-tests): no draft will be created"
        return
    fi
    step "Tests"
    "${test_cmd[@]}" || fail "tests failed"
}

build() {
    step "Build universal app"
    "${bundle_cmd[@]}" || fail "build failed"
    [[ -x "$binary" ]] || fail "$binary missing after the build"
    check_unchanged "during the build"
}

check_universal() {
    step "Check architectures"
    local archs
    archs=$("${lipo_cmd[@]}" -archs "$binary") || fail "lipo -archs failed"
    archs=" ${archs//$'\n'/ } "
    [[ "$archs" == *" arm64 "* && "$archs" == *" x86_64 "* ]] || fail "binary is not universal (archs:${archs% })"
}

sign() {
    step "Sign ($identity)"
    # No --deep: the helper is signed first, then the app, whose seal covers the helper.
    "${codesign_cmd[@]}" --force --options runtime --timestamp --sign "$identity" "$app/Contents/MacOS/dustpan-space-watch" \
        || fail "codesign failed for the space watch helper"
    "${codesign_cmd[@]}" --force --options runtime --timestamp --sign "$identity" "$app" || fail "codesign failed"
    # Without --deep, verifying the app does not look at nested code: check the helper itself, so that a bad
    # signature fails here and not at notarization.
    "${codesign_cmd[@]}" --verify --strict --verbose=2 "$app/Contents/MacOS/dustpan-space-watch" \
        || fail "space watch helper signature does not verify"
    "${codesign_cmd[@]}" --verify --strict --verbose=2 "$app" || fail "signature does not verify"
}

smoke() {
    step "Smoke launch the signed app"
    "${smoke_cmd[@]}" || fail "the signed app did not start"
}

notarize() {
    step "Notarize (profile $notary_profile)"
    local zip=$out_dir/dustpan-notarize.zip json status id
    ditto -c -k --keepParent "$app" "$zip" || fail "ditto failed"
    json=$("${notarytool_cmd[@]}" submit "$zip" --keychain-profile "$notary_profile" --wait --output-format json) \
        || true
    rm -f "$zip"
    status=$(plutil -extract status raw - <<< "$json" 2>/dev/null) \
        || fail "notarytool returned no status: ${json:-no output}"
    if [[ "$status" != Accepted ]]; then
        id=$(plutil -extract id raw - <<< "$json" 2>/dev/null || echo "<submission id>")
        echo "release: notarization status '$status' (submission $id). The log:" >&2
        echo "  xcrun notarytool log $id --keychain-profile \"$notary_profile\"" >&2
        exit 1
    fi
}

staple() {
    step "Staple"
    local attempt
    for attempt in 1 2 3; do
        if "${stapler_cmd[@]}" staple "$app"; then return; fi
        if ((attempt < 3)); then
            warn "stapler failed (attempt $attempt of 3), retrying: the ticket may not be published yet"
            sleep "${STAPLE_RETRY_PAUSE:-10}"
        fi
    done
    fail "stapler failed after 3 attempts"
}

gatekeeper() {
    step "Gatekeeper"
    local assessment
    assessment=$("${spctl_cmd[@]}" --assess --type execute --verbose=4 "$app" 2>&1) \
        || fail "Gatekeeper rejects the app: ${assessment//$'\n'/; }"
    grep -qF "source=Notarized Developer ID" <<< "$assessment" \
        || fail "Gatekeeper does not report source=Notarized Developer ID: ${assessment//$'\n'/; }"
}

package() {
    if ((dry_run)); then zip_name=dustpan-$version-dryrun.zip; else zip_name=dustpan-$version.zip; fi
    step "Package $out_dir/$zip_name"
    ditto -c -k --keepParent "$app" "$out_dir/$zip_name" || fail "ditto failed"
    (cd "$out_dir" && shasum -a 256 "$zip_name" > "$zip_name.sha256") || fail "shasum failed"
    cat "$out_dir/$zip_name.sha256"
}

draft() {
    if ((dry_run)); then step "No draft release (--dry-run)"; return; fi
    if ((skip_tests)); then step "No draft release (--skip-tests)"; return; fi
    check_unchanged "before the draft"
    step "Draft GitHub release v$version"
    local url
    url=$("${gh_cmd[@]}" release create "v$version" "$out_dir/$zip_name" "$out_dir/$zip_name.sha256" \
        --draft --target "$head" --title "dustpan $version" --notes-file "$notes") || fail "gh release create failed"
    echo "Draft: $url"
    echo "Nothing is published yet: review the draft and publish it on GitHub yourself (that creates tag v$version)."
}

rm -rf "$out_dir"
mkdir -p "$out_dir"
preflight
tests
build
check_universal
sign
smoke
if ((!dry_run)); then
    notarize
    staple
    gatekeeper
fi
package
draft
