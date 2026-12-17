#!/bin/bash
# Points the Homebrew cask at the published release of the version in VERSION.
# Usage: scripts/bump-cask.sh <path to a clone of Arshev/homebrew-tap>
# Rewrites <tap>/Casks/dustpan.rb (version and sha256), checks it with brew when brew is installed, then
# prints the commit and push commands. It never runs git: the tap is committed and pushed by hand.
set -euo pipefail

die() {
    echo "$*" >&2
    exit 1
}

[[ $# -eq 1 ]] || die "usage: scripts/bump-cask.sh <tap clone path>"
# Resolve the tap before changing directory: a relative path means relative to where the user stands.
tap=$(cd "$1" 2>/dev/null && pwd -P) || die "$1 is not a directory: pass a clone of Arshev/homebrew-tap"
cd "$(dirname "$0")/.."
# shellcheck source=lib/bundle.sh
source scripts/lib/bundle.sh
cask="$tap/Casks/dustpan.rb"
[[ -f "$cask" ]] || die "$cask not found: pass a clone of Arshev/homebrew-tap"

version=$(read_version VERSION)
tag="v$version"

state=$(gh release view "$tag" --repo Arshev/dustpan --json isDraft,isPrerelease \
    --jq '"\(.isDraft) \(.isPrerelease)"') || die "cannot read release $tag: is it published, and is gh logged in?"
case "$state" in
    "false false") ;;
    "true "*) die "release $tag is still a draft: publish it first" ;;
    *) die "release $tag is a prerelease: the cask follows published releases only" ;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
gh release download "$tag" --repo Arshev/dustpan --pattern "dustpan-$version.zip.sha256" --dir "$work" \
    || die "cannot download dustpan-$version.zip.sha256 from release $tag"
sha=$(awk 'NR == 1 { print $1 }' "$work/dustpan-$version.zip.sha256" 2>/dev/null || true)
[[ "$sha" =~ ^[0-9a-f]{64}$ ]] || die "dustpan-$version.zip.sha256 does not start with a 64-character sha256"

[[ $(grep -c '^  version "[^"]*"$' "$cask") -eq 1 ]] || die "Casks/dustpan.rb must have exactly one '  version \"…\"' line"
[[ $(grep -c '^  sha256 "[^"]*"$' "$cask") -eq 1 ]] || die "Casks/dustpan.rb must have exactly one '  sha256 \"…\"' line"

if grep -qxF "  version \"$version\"" "$cask" && grep -qxF "  sha256 \"$sha\"" "$cask"; then
    echo "Casks/dustpan.rb is already at $version"
    exit 0
fi

awk -v v="$version" -v s="$sha" '
    /^  version "[^"]*"$/ { print "  version \"" v "\""; next }
    /^  sha256 "[^"]*"$/ { print "  sha256 \"" s "\""; next }
    { print }
' "$cask" > "$cask.new"
mv "$cask.new" "$cask"
echo "Casks/dustpan.rb rewritten to $version"

if command -v brew >/dev/null 2>&1; then
    brew style "$cask" || die "brew style failed: Casks/dustpan.rb was rewritten to $version, fix the findings before committing"
    brew_repo=$(brew --repository) || brew_repo=""
    tapped="$brew_repo/Library/Taps/arshev/homebrew-tap"
    if [[ -n "$brew_repo" && -d "$tapped" && "$(cd "$tapped" && pwd -P)" == "$(cd "$tap" && pwd -P)" ]]; then
        brew audit --cask --strict arshev/tap/dustpan \
            || die "brew audit failed: Casks/dustpan.rb was rewritten to $version, fix the findings before committing"
    else
        echo "warning: brew audit skipped: $tap is not what brew has tapped as arshev/tap (or brew --repository failed)." >&2
        printf 'Run it yourself: brew audit --cask --strict arshev/tap/dustpan (after brew tap arshev/tap %q)\n' "$tap" >&2
    fi
fi

echo "Next, in the tap:"
printf '  git -C %q commit -am "dustpan %s"\n' "$tap" "$version"
printf '  git -C %q push\n' "$tap"
