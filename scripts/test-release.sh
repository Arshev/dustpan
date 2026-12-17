#!/bin/bash
# Exercises scripts/release.sh end to end on stubs: no certificate, no network, no gh login, no Swift build.
# Each case runs a copy of the script in a fresh temporary git repository on `main` whose `origin` is a local
# bare repository. External programs are symlinks to scripts/test-support/stub.sh, which logs every call;
# the cases check the exit code, the output and the call log. git is logged and passed through to the real git.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$(pwd)

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
real_git=$(command -v git)
failures=0

readonly IDENTITY="Developer ID Application: Example Name (TEAMID1234)"
readonly STUBBED=(codesign notarytool stapler spctl gh lipo security git TEST_CMD BUNDLE_CMD SMOKE_CMD)

# Fixture git without the user's config (signing, hooks, identity).
fgit() { GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 "$real_git" -c user.name=test \
    -c user.email=test@example.invalid -c commit.gpgsign=false -c init.defaultBranch=main "$@"; }

# setup <case>: repo with a release-ready commit pushed to origin, a fake built app, and stubs answering as
# on a healthy machine. Sets: dir repo log stubs bin.
setup() {
    dir="$tmp/$1"
    repo="$dir/repo" log="$dir/calls.log" stubs="$dir/stubs" bin="$dir/bin"
    mkdir -p "$repo/scripts/lib" "$stubs" "$bin"
    : > "$log"

    cp "$root/scripts/release.sh" "$repo/scripts/"
    cp "$root/scripts/lib/bundle.sh" "$repo/scripts/lib/"
    printf '0.1.0\n' > "$repo/VERSION"
    printf 'build/\n' > "$repo/.gitignore"
    printf '# Changelog\n\n## 0.1.0\n\nFirst release.\n\n## 0.0.1\n\nOlder notes.\n' > "$repo/CHANGELOG.md"
    fgit -C "$repo" init -q
    fgit -C "$repo" add -A
    fgit -C "$repo" commit -q -m "release 0.1.0"
    fgit clone -q --bare "$repo" "$dir/origin.git"
    fgit -C "$repo" remote add origin "$dir/origin.git"
    fgit -C "$repo" fetch -q origin

    mkdir -p "$repo/build/dustpan.app/Contents/MacOS"
    printf 'fake binary\n' > "$repo/build/dustpan.app/Contents/MacOS/Dustpan"
    chmod +x "$repo/build/dustpan.app/Contents/MacOS/Dustpan"

    local name
    for name in "${STUBBED[@]}"; do ln -s "$root/scripts/test-support/stub.sh" "$bin/$name"; done
    echo "$real_git" > "$stubs/git.real"
    echo "x86_64 arm64" > "$stubs/lipo.out"
    printf '  1) 0123456789ABCDEF0123456789ABCDEF01234567 "%s"\n     1 valid identities found\n' "$IDENTITY" \
        > "$stubs/security.out"
    echo 1 > "$stubs/gh_release_view.status"
    echo "release not found" > "$stubs/gh_release_view.out"
    echo "https://github.com/example/dustpan/releases/tag/untagged-0123" > "$stubs/gh_release_create.out"
    echo '{"id":"abc","message":"Processing complete","status":"Accepted"}' > "$stubs/notarytool.out"
    printf 'build/dustpan.app: accepted\nsource=Notarized Developer ID\norigin=%s\n' "$IDENTITY" \
        > "$stubs/spctl.out"
}

# run_release [args…]: runs the copied script with the stubs. Sets: out status.
run_release() {
    status=0
    out=$(cd "$repo" && env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
        STUB_LOG="$log" STUB_DIR="$stubs" \
        DUSTPAN_SIGN_IDENTITY="${SIGN_IDENTITY-$IDENTITY}" DUSTPAN_NOTARY_PROFILE="${NOTARY_PROFILE-}" \
        CODESIGN="$bin/codesign" NOTARYTOOL="$bin/notarytool" STAPLER="$bin/stapler" SPCTL="$bin/spctl" \
        STAPLE_RETRY_PAUSE=0 GH="${GH_PROGRAM-$bin/gh}" LIPO="$bin/lipo" SECURITY="$bin/security" GIT="$bin/git" SWIFT=/usr/bin/false \
        TEST_CMD="$bin/TEST_CMD" BUNDLE_CMD="$bin/BUNDLE_CMD" SMOKE_CMD="$bin/SMOKE_CMD" \
        scripts/release.sh "$@" 2>&1) || status=$?
}

case_name=""
fail() {
    echo "FAIL $case_name: $*"
    failures=$((failures + 1))
}
expect_status() { [[ "$status" == "$1" ]] || fail "exit $status, expected $1; output:"$'\n'"$out"; }
expect_out() { [[ "$out" == *"$1"* ]] || fail "output lacks '$1'; output:"$'\n'"$out"; }
logged() { grep -qF -- "$1" "$log"; } # any log line contains the text
expect_logged() { logged "$1" || fail "not called: $1"; }
expect_not_logged() { if logged "$1"; then fail "called: $(grep -F -- "$1" "$log" | head -1)"; fi; }
# expect_in_order <prefix>…: log lines starting with these prefixes appear in this order.
expect_in_order() {
    local last=0 prefix line
    for prefix in "$@"; do
        line=$(awk -v start="$last" -v p="$prefix" 'NR > start && index($0, p) == 1 { print NR; exit }' "$log")
        if [[ -z "$line" ]]; then
            fail "no call starting with '$prefix' after log line $last; log:"$'\n'"$(cat "$log")"
            return
        fi
        last=$line
    done
}
begin() { case_name=$1; setup "$1"; }
end() { echo "done $case_name"; }

# --- real mode -------------------------------------------------------------------------------------------

begin happy_path_creates_draft
run_release
expect_status 0
expect_not_logged "--deep"
sha=$(fgit -C "$repo" rev-parse HEAD)
expect_in_order \
    "TEST_CMD" \
    "BUNDLE_CMD" \
    "lipo -archs build/dustpan.app/Contents/MacOS/Dustpan" \
    "codesign --force --options runtime --timestamp --sign $IDENTITY build/dustpan.app/Contents/MacOS/dustpan-space-watch" \
    "codesign --force --options runtime --timestamp --sign $IDENTITY build/dustpan.app" \
    "codesign --verify --strict --verbose=2 build/dustpan.app/Contents/MacOS/dustpan-space-watch" \
    "codesign --verify --strict --verbose=2 build/dustpan.app" \
    "SMOKE_CMD" \
    "notarytool submit build/release/dustpan-notarize.zip --keychain-profile dustpan-notary --wait --output-format json" \
    "stapler staple build/dustpan.app" \
    "spctl --assess --type execute --verbose=4 build/dustpan.app" \
    "gh release create v0.1.0 build/release/dustpan-0.1.0.zip build/release/dustpan-0.1.0.zip.sha256 --draft --target $sha --title dustpan 0.1.0 --notes-file build/release/notes.md"
expect_logged "git fetch"
expect_out "note: TEST_CMD is overridden"
expect_logged "gh release view v0.1.0"
expect_logged "security find-identity -v -p codesigning"
[[ -f "$repo/build/release/dustpan-0.1.0.zip" ]] || fail "zip missing"
(cd "$repo/build/release" && shasum -a 256 -c dustpan-0.1.0.zip.sha256 >/dev/null 2>&1) || fail "shasum -c rejects the .sha256"
listing=$(unzip -l "$repo/build/release/dustpan-0.1.0.zip" 2>/dev/null || true)
[[ "$listing" == *"dustpan.app/Contents/MacOS/Dustpan"* ]] || fail "zip does not contain dustpan.app"
[[ "$(cat "$repo/build/release/notes.md" 2>/dev/null)" == *"First release."* ]] || fail "notes lack the 0.1.0 section"
[[ "$(cat "$repo/build/release/notes.md" 2>/dev/null)" != *"Older notes."* ]] || fail "notes include the next section"
expect_out "https://github.com/example/dustpan/releases/tag/untagged-0123"
expect_out "publish"
end

begin real_run_prints_overrides
run_release
expect_status 0
expect_out "note: TEST_CMD is overridden"
expect_out "note: GH is overridden"
end

begin secrets_never_in_arguments
run_release
expect_status 0
if grep -qiE 'password|--apple-id' "$log"; then fail "a call carries a password or --apple-id"; fi
if [[ "$out" =~ [Pp]assword ]]; then fail "output mentions a password"; fi
end

begin custom_notary_profile_used
NOTARY_PROFILE=other-profile run_release
expect_status 0
expect_logged "--keychain-profile other-profile"
end

begin dirty_tree_refused
echo change >> "$repo/VERSION"
run_release
expect_status 1
expect_out "not clean"
expect_not_logged "BUNDLE_CMD"
end

begin untracked_file_refused
echo stray > "$repo/notes.txt"
run_release
expect_status 1
expect_out "not clean"
expect_not_logged "BUNDLE_CMD"
end

begin not_main_refused
fgit -C "$repo" checkout -q -b feature
run_release
expect_status 1
expect_out "main"
expect_not_logged "BUNDLE_CMD"
end

begin behind_origin_refused
# origin/main moves ahead without the local tracking ref knowing: only a fetch reveals it.
tree=$(fgit -C "$repo" rev-parse 'HEAD^{tree}')
next=$(fgit --git-dir="$dir/origin.git" commit-tree "$tree" -p main -m next)
fgit --git-dir="$dir/origin.git" update-ref refs/heads/main "$next"
run_release
expect_status 1
expect_out "origin/main"
expect_logged "git fetch"
expect_not_logged "BUNDLE_CMD"
end

begin ahead_of_origin_refused
echo more >> "$repo/CHANGELOG.md"
fgit -C "$repo" commit -q -am "unpushed"
run_release
expect_status 1
expect_out "origin/main"
expect_not_logged "BUNDLE_CMD"
end

begin bad_version_refused
printf '0.1\n' > "$repo/VERSION"
fgit -C "$repo" commit -q -am "bad version"
fgit --git-dir="$dir/origin.git" fetch -q "$repo" main:main
fgit -C "$repo" fetch -q origin
run_release
expect_status 1
expect_out "VERSION must be MAJOR.MINOR.PATCH"
expect_not_logged "BUNDLE_CMD"
end

begin identity_missing_refused
printf '     0 valid identities found\n' > "$stubs/security.out"
run_release
expect_status 1
expect_out "not found"
expect_logged "security find-identity -v -p codesigning"
expect_not_logged "TEST_CMD"
expect_not_logged "BUNDLE_CMD"
end

begin identity_as_hash_accepted
SIGN_IDENTITY=0123456789abcdef0123456789abcdef01234567 run_release
expect_status 0
expect_logged "codesign --force --options runtime --timestamp --sign 0123456789abcdef0123456789abcdef01234567 build/dustpan.app/Contents/MacOS/dustpan-space-watch"
expect_logged "codesign --force --options runtime --timestamp --sign 0123456789abcdef0123456789abcdef01234567 build/dustpan.app"
end

begin identity_hash_unknown_refused
SIGN_IDENTITY=fedcba9876543210fedcba9876543210fedcba98 run_release
expect_status 1
expect_out "not found"
expect_not_logged "BUNDLE_CMD"
end

begin identity_unset_refused
SIGN_IDENTITY="" run_release
expect_status 1
expect_out "DUSTPAN_SIGN_IDENTITY"
expect_not_logged "BUNDLE_CMD"
end

begin existing_release_refused
echo 0 > "$stubs/gh_release_view.status"
run_release
expect_status 1
expect_out "already exists"
expect_not_logged "BUNDLE_CMD"
expect_not_logged "gh release create"
end

begin gh_unavailable_refused
echo "To get started with GitHub CLI, please run:  gh auth login" > "$stubs/gh_release_view.out"
run_release
expect_status 1
expect_out "gh auth login"
expect_not_logged "BUNDLE_CMD"
end

begin gh_missing_refused
GH_PROGRAM="$dir/no-such-gh" run_release
expect_status 1
expect_out "gh is not installed"
expect_not_logged "BUNDLE_CMD"
expect_not_logged "notarytool"
end

begin gh_error_mentioning_not_found_refused
echo "gh: command not found" > "$stubs/gh_release_view.out"
run_release
expect_status 1
expect_out "gh release view failed"
expect_not_logged "notarytool"
end

begin existing_tag_refused
fgit --git-dir="$dir/origin.git" update-ref refs/tags/v0.1.0 main
run_release
expect_status 1
expect_out "already exists"
expect_logged "git ls-remote"
expect_not_logged "BUNDLE_CMD"
end

begin changelog_section_missing_refused
printf '# Changelog\n\n## 0.0.1\n\nOlder notes.\n' > "$repo/CHANGELOG.md"
fgit -C "$repo" commit -q -am "no section"
fgit --git-dir="$dir/origin.git" fetch -q "$repo" main:main
fgit -C "$repo" fetch -q origin
run_release
expect_status 1
expect_out "## 0.1.0"
expect_not_logged "BUNDLE_CMD"
end

begin tests_failing_stop_before_build
echo 1 > "$stubs/TEST_CMD.status"
run_release
expect_status 1
expect_out "tests failed"
expect_not_logged "BUNDLE_CMD"
end

begin single_arch_refused
echo arm64 > "$stubs/lipo.out"
run_release
expect_status 1
expect_out "universal"
expect_logged "lipo -archs"
expect_not_logged "codesign --"
end

begin notary_rejected_stops_before_draft
echo '{"id":"abc","message":"Processing complete","status":"Invalid"}' > "$stubs/notarytool.out"
run_release
expect_status 1
expect_out 'xcrun notarytool log abc --keychain-profile "dustpan-notary"'
expect_not_logged "stapler"
expect_not_logged "gh release create"
end

begin notary_unreadable_refused
echo 'Error: no keychain profile' > "$stubs/notarytool.out"
echo 69 > "$stubs/notarytool.status"
run_release
expect_status 1
expect_out "notarytool"
expect_not_logged "stapler"
expect_not_logged "gh release create"
end

begin tree_changed_during_build_refused
rm "$bin/BUNDLE_CMD"
cat > "$bin/BUNDLE_CMD" <<EOS
#!/bin/bash
echo BUNDLE_CMD >> "$log"
echo 9.9.9 > VERSION
EOS
chmod +x "$bin/BUNDLE_CMD"
run_release
expect_status 1
expect_out "not clean"
expect_not_logged "notarytool"
expect_not_logged "gh release create"
end

begin head_changed_during_build_refused
rm "$bin/BUNDLE_CMD"
cat > "$bin/BUNDLE_CMD" <<EOS
#!/bin/bash
echo BUNDLE_CMD >> "$log"
git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q --allow-empty -m moved
EOS
chmod +x "$bin/BUNDLE_CMD"
run_release
expect_status 1
expect_out "HEAD changed"
expect_not_logged "notarytool"
expect_not_logged "gh release create"
end

begin tree_changed_before_draft_refused
rm "$bin/spctl"
cat > "$bin/spctl" <<EOS
#!/bin/bash
echo "spctl \$*" >> "$log"
echo "source=Notarized Developer ID"
echo 9.9.9 > VERSION
EOS
chmod +x "$bin/spctl"
run_release
expect_status 1
expect_out "not clean"
expect_logged "notarytool submit"
expect_not_logged "gh release create"
end

# stapler that fails the first $1 calls, then succeeds.
flaky_stapler() {
    rm "$bin/stapler"
    cat > "$bin/stapler" <<EOS
#!/bin/bash
echo "stapler \$*" >> "$log"
n=\$(grep -c '^stapler ' "$log")
[[ \$n -gt $1 ]]
EOS
    chmod +x "$bin/stapler"
}

begin staple_retries_then_succeeds
flaky_stapler 2
run_release
expect_status 0
[[ $(grep -c '^stapler ' "$log") == 3 ]] || fail "stapler not called exactly 3 times"
expect_logged "gh release create"
end

begin staple_gives_up_after_three
flaky_stapler 3
run_release
expect_status 1
expect_out "stapler failed after 3 attempts"
[[ $(grep -c '^stapler ' "$log") == 3 ]] || fail "stapler not called exactly 3 times"
expect_not_logged "spctl"
expect_not_logged "gh release create"
end

begin spctl_not_notarized_refused
printf 'build/dustpan.app: accepted\nsource=Developer ID\n' > "$stubs/spctl.out"
run_release
expect_status 1
expect_out "source=Notarized Developer ID"
expect_not_logged "gh release create"
end

begin skip_tests_never_drafts
run_release --skip-tests
expect_status 0
expect_not_logged "TEST_CMD"
expect_logged "BUNDLE_CMD"
expect_not_logged "gh release create"
[[ -f "$repo/build/release/dustpan-0.1.0.zip" ]] || fail "zip missing"
end

begin unknown_argument_exits_2
run_release --password
expect_status 2
expect_not_logged "TEST_CMD"
end

# --- dry run ---------------------------------------------------------------------------------------------

begin dry_run_never_notarizes_or_publishes
run_release --dry-run
expect_status 0
expect_logged "TEST_CMD"
expect_in_order "BUNDLE_CMD" "lipo -archs" \
    "codesign --force --options runtime --timestamp --sign - build/dustpan.app/Contents/MacOS/dustpan-space-watch" \
    "codesign --force --options runtime --timestamp --sign - build/dustpan.app" \
    "codesign --verify --strict --verbose=2 build/dustpan.app/Contents/MacOS/dustpan-space-watch" \
    "codesign --verify --strict --verbose=2 build/dustpan.app" "SMOKE_CMD"
expect_not_logged "notarytool"
expect_not_logged "stapler"
expect_not_logged "spctl"
expect_not_logged "gh"
expect_not_logged "git fetch"
expect_not_logged "git ls-remote"
expect_not_logged "security"
[[ -f "$repo/build/release/dustpan-0.1.0-dryrun.zip" ]] || fail "dryrun zip missing"
[[ ! -e "$repo/build/release/dustpan-0.1.0.zip" ]] || fail "dry run wrote a release-named zip"
(cd "$repo/build/release" && shasum -a 256 -c dustpan-0.1.0-dryrun.zip.sha256 >/dev/null 2>&1) || fail "shasum -c rejects the .sha256"
[[ "$out" != *"is overridden"* ]] || fail "dry run prints override notes"
end

begin dry_run_warns_on_feature_branch
fgit -C "$repo" checkout -q -b feature
echo more >> "$repo/CHANGELOG.md"
fgit -C "$repo" commit -q -am "feature work"
run_release --dry-run --skip-tests
expect_status 0
expect_out "warning"
expect_out "main"
expect_logged "BUNDLE_CMD"
expect_not_logged "git fetch"
end

begin dry_run_warns_on_missing_changelog
fgit -C "$repo" rm -q CHANGELOG.md
fgit -C "$repo" commit -q -m "no changelog"
run_release --dry-run
expect_status 0
expect_out "warning"
expect_out "## 0.1.0"
[[ -f "$repo/build/release/notes.md" && ! -s "$repo/build/release/notes.md" ]] || fail "notes placeholder not empty"
end

begin dry_run_refuses_dirty_tree
echo change >> "$repo/VERSION"
run_release --dry-run
expect_status 1
expect_out "not clean"
expect_not_logged "BUNDLE_CMD"
end

begin dry_run_refuses_bad_version
printf 'v0.1.0\n' > "$repo/VERSION"
fgit -C "$repo" commit -q -am "bad version"
run_release --dry-run
expect_status 1
expect_out "VERSION must be MAJOR.MINOR.PATCH"
expect_not_logged "BUNDLE_CMD"
end

begin dry_run_ignores_identity
SIGN_IDENTITY="" run_release --dry-run
expect_status 0
expect_logged "--sign -"
end

if [ "$failures" -ne 0 ]; then
    echo "$failures check(s) failed"
    exit 1
fi
echo "All release checks passed"
