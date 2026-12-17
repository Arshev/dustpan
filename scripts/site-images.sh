#!/bin/bash
# Copies the screenshots for the site from the snapshot test references (synthetic data only) into site/images/
# and writes site/images/icon.png (256 px) from the app icon. Run it after re-recording the snapshots and commit
# the result: the Pages workflow publishes site/ as it is and runs nothing.
# Fails before writing anything if a source is missing.
set -euo pipefail
cd "$(dirname "$0")/.."

snapshots=Tests/DustpanTests/__Snapshots__
icon=Sources/Dustpan/Resources/AppIcon.icns
out=site/images

names=()
for screen in results confirm-sheet; do
    for theme in light dark; do
        for lang in en ru; do
            names+=("$screen-$theme-$lang.png")
        done
    done
done

missing=0
for name in "${names[@]}"; do
    if [[ ! -f "$snapshots/$name" ]]; then
        echo "site-images: $snapshots/$name not found" >&2
        missing=1
    fi
done
if [[ ! -f "$icon" ]]; then
    echo "site-images: $icon not found" >&2
    missing=1
fi
((missing == 0)) || exit 1

mkdir -p "$out"
for name in "${names[@]}"; do
    cp "$snapshots/$name" "$out/$name"
done
sips -s format png -Z 256 "$icon" --out "$out/icon.png" >/dev/null
echo "site-images: ${#names[@]} screenshots and icon.png in $out"
