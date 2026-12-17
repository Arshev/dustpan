#!/bin/bash
# Exercises scripts/bump-cask.sh on stubs: no gh login, no network, no Homebrew. Each case runs a copy of the
# script in a temporary repository (VERSION 0.2.0) against a fake tap holding the cask template. gh, brew and
# git are symlinks to scripts/test-support/stub.sh, which logs every call; git only logs, so any git call in
# the log is a failure. PATH is the stub dir plus /usr/bin:/bin, so the real Homebrew is never found.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$(pwd)

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0

readonly NEW_SHA="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
readonly TEMPLATE="$root/packaging/homebrew/dustpan.rb"

# setup <case> [--no-brew]: repo, fake tap (its path holds a space), stubs answering as on a healthy machine.
# Sets: dir repo tap cask log stubs bin.
setup() {
    local name=$1 with_brew=yes
    [[ "${2-}" == "--no-brew" ]] && with_brew=no
    dir="$tmp/$name"
    repo="$dir/repo" tap="$dir/tap dir" log="$dir/calls.log" stubs="$dir/stubs" bin="$dir/bin"
    cask="$tap/Casks/dustpan.rb"
    mkdir -p "$repo/scripts/lib" "$tap/Casks" "$stubs" "$bin"
    : > "$log"
    cp "$root/scripts/bump-cask.sh" "$repo/scripts/" 2>/dev/null || true
    cp "$root/scripts/lib/bundle.sh" "$repo/scripts/lib/"
    printf '0.2.0\n' > "$repo/VERSION"
    cp "$TEMPLATE" "$cask"

    local program
    for program in gh git; do ln -s "$root/scripts/test-support/stub.sh" "$bin/$program"; done
    if [[ "$with_brew" == yes ]]; then ln -s "$root/scripts/test-support/stub.sh" "$bin/brew"; fi
    echo "false false" > "$stubs/gh_release_view.out"
    cat > "$stubs/download.sh" <<'DL'
#!/bin/bash
# Stands in for `gh release download … --dir <dir>`: writes the checksum file the release script uploads.
dir=""
while [[ $# -gt 0 ]]; do
    if [[ "$1" == "--dir" ]]; then dir=$2; shift; fi
    shift
done
printf '%s  dustpan-0.2.0.zip\n' "${DOWNLOADED_SHA:?}" > "$dir/dustpan-0.2.0.zip.sha256"
DL
    chmod +x "$stubs/download.sh"
    echo "$stubs/download.sh" > "$stubs/gh_release_download.real"
    mkdir -p "$dir/brewrepo/Library/Taps/arshev"
    ln -s "$tap" "$dir/brewrepo/Library/Taps/arshev/homebrew-tap"
    echo "$dir/brewrepo" > "$stubs/brew_--repository.out"
}

# run_bump_from <cwd> [args…]: as run_bump, from another working directory.
run_bump_from() {
    local cwd=$1
    shift
    status=0
    out=$(cd "$cwd" && env PATH="$bin:/usr/bin:/bin" STUB_LOG="$log" STUB_DIR="$stubs" \
        DOWNLOADED_SHA="${DOWNLOADED_SHA-$NEW_SHA}" "$repo/scripts/bump-cask.sh" "$@" 2>&1) || status=$?
}

# run_bump [args…]: runs the copied script with the stubs. Sets: out status.
run_bump() {
    status=0
    out=$(cd "$repo" && env PATH="$bin:/usr/bin:/bin" STUB_LOG="$log" STUB_DIR="$stubs" \
        DOWNLOADED_SHA="${DOWNLOADED_SHA-$NEW_SHA}" scripts/bump-cask.sh "$@" 2>&1) || status=$?
}

case_name=""
begin() { case_name=$1; }
end() { :; }
fail() {
    echo "FAIL $case_name: $*"
    failures=$((failures + 1))
}
expect_status() { [[ "$status" == "$1" ]] || fail "exit $status, expected $1; output:"$'\n'"$out"; }
expect_out() { [[ "$out" == *"$1"* ]] || fail "output lacks '$1'; output:"$'\n'"$out"; }
expect_not_out() { [[ "$out" != *"$1"* ]] || fail "output has '$1'; output:"$'\n'"$out"; }
logged() { grep -qF -- "$1" "$log"; }
logged_at_start() { grep -q -- "^$1" "$log"; }
expect_logged() { logged "$1" || fail "not called: $1"; }
expect_not_logged() { if logged "$1"; then fail "called: $(grep -F -- "$1" "$log" | head -1)"; fi; }
expect_logged_at_start() { logged_at_start "$1" || fail "no call starting with: $1"; }
expect_not_logged_at_start() { if logged_at_start "$1"; then fail "called: $(grep -- "^$1" "$log" | head -1)"; fi; }
expect_cask_untouched() { cmp -s "$cask" "$TEMPLATE" || fail "cask changed"; }

begin template_values
grep -qxF '  version "0.1.0"' "$TEMPLATE" || fail "template version is not 0.1.0"
grep -qxF '  sha256 "95babbc6542f1051274964104a57a775cf46190ccc6447f18e53cb50475bd69f"' "$TEMPLATE" \
    || fail "template sha256 is not the 0.1.0 one"
end

begin published
setup published
run_bump "$tap"
expect_status 0
grep -qxF '  version "0.2.0"' "$cask" || fail "cask lacks version 0.2.0"
grep -qxF "  sha256 \"$NEW_SHA\"" "$cask" || fail "cask lacks the new sha"
changed=$(diff "$TEMPLATE" "$cask" | grep -c '^[<>]' || true)
[[ "$changed" == 4 ]] || fail "diff shows $changed changed lines, expected 2 removed + 2 added"
expect_out "git -C"
expect_out "push"
expect_not_logged_at_start "git"
tap_real=$(cd "$tap" && pwd -P)
expect_logged "brew style $tap_real/Casks/dustpan.rb"
expect_logged "brew audit --cask --strict arshev/tap/dustpan"
expect_logged_at_start "gh release view v0.2.0 --repo Arshev/dustpan"
expect_logged_at_start "gh release download v0.2.0 --repo Arshev/dustpan --pattern dustpan-0.2.0.zip.sha256 --dir"
expect_out "git -C ${tap_real// /\\ } commit"
end

begin draft
setup draft
echo "true false" > "$stubs/gh_release_view.out"
run_bump "$tap"
expect_status 1
expect_out "draft"
expect_cask_untouched
expect_not_logged_at_start "gh release download"
end

begin prerelease
setup prerelease
echo "false true" > "$stubs/gh_release_view.out"
run_bump "$tap"
expect_status 1
expect_out "prerelease"
expect_cask_untouched
expect_not_logged_at_start "gh release download"
end

begin bad_sha
setup bad_sha
DOWNLOADED_SHA=nothex run_bump "$tap"
expect_status 1
expect_out "64-character"
expect_cask_untouched
end

begin short_sha
setup short_sha
DOWNLOADED_SHA=${NEW_SHA:1} run_bump "$tap"
expect_status 1
expect_out "64-character"
expect_cask_untouched
end

begin uppercase_sha
setup uppercase_sha
DOWNLOADED_SHA=$(tr a-f A-F <<< "$NEW_SHA") run_bump "$tap"
expect_status 1
expect_out "64-character"
expect_cask_untouched
end

begin download_fails
setup download_fails
rm "$stubs/gh_release_download.real"
echo 1 > "$stubs/gh_release_download.status"
run_bump "$tap"
expect_status 1
expect_out "cannot download"
expect_cask_untouched
end

begin two_version_lines
setup two_version_lines
printf '  version "0.0.9"\n' >> "$cask"
cp "$cask" "$dir/before.rb"
run_bump "$tap"
expect_status 1
expect_out "exactly one"
cmp -s "$cask" "$dir/before.rb" || fail "cask changed"
end

begin relative_tap
setup relative_tap
run_bump_from "$dir" "tap dir"
expect_status 0
grep -qxF '  version "0.2.0"' "$cask" || fail "cask lacks version 0.2.0"
end

begin tap_not_a_directory
setup tap_not_a_directory
run_bump "$dir/nowhere"
expect_status 1
expect_out "not a directory"
expect_not_logged_at_start "gh"
end

begin brew_repository_fails
setup brew_repository_fails
echo 1 > "$stubs/brew_--repository.status"
rm "$stubs/brew_--repository.out"
run_bump "$tap"
expect_status 0
expect_out "audit skipped"
expect_not_logged_at_start "brew audit"
end

begin no_cask
setup no_cask
rm "$cask"
run_bump "$tap"
expect_status 1
expect_out "Casks/dustpan.rb"
expect_not_logged_at_start "gh"
end

begin usage
setup usage
run_bump
expect_status 1
expect_out "usage"
end

begin already_current
setup already_current
run_bump "$tap"
expect_status 0
run_bump "$tap"
expect_status 0
expect_out "already at 0.2.0"
end

begin no_brew
setup no_brew --no-brew
run_bump "$tap"
expect_status 0
expect_not_out "audit failed"
expect_not_logged_at_start "brew"
grep -qxF '  version "0.2.0"' "$cask" || fail "cask lacks version 0.2.0"
end

begin style_fails
setup style_fails
echo 1 > "$stubs/brew_style.status"
run_bump "$tap"
expect_status 1
expect_out "rewritten"
expect_not_logged_at_start "brew audit"
end

begin audit_fails
setup audit_fails
echo 1 > "$stubs/brew_audit.status"
run_bump "$tap"
expect_status 1
expect_out "rewritten"
end

begin untapped
setup untapped
mkdir -p "$dir/other/Library/Taps"
echo "$dir/other" > "$stubs/brew_--repository.out"
run_bump "$tap"
expect_status 0
expect_out "audit skipped"
expect_out "brew audit --cask --strict arshev/tap/dustpan"
expect_not_logged_at_start "brew audit"
end

if [ "$failures" -ne 0 ]; then
    echo "$failures check(s) failed"
    exit 1
fi
echo "All cask bump checks passed"
