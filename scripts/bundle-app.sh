#!/bin/bash
# Builds a universal release binary and wraps it into build/dustpan.app.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=lib/bundle.sh
source scripts/lib/bundle.sh

version=$(read_version "${DUSTPAN_VERSION_FILE:-VERSION}")
build=$(git rev-list --count HEAD 2>/dev/null || echo 0)

build_args=(-c release --arch arm64 --arch x86_64)
swift build "${build_args[@]}"
bin_dir=$(swift build "${build_args[@]}" --show-bin-path)

app=build/dustpan.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Library/LaunchAgents"
cp "$bin_dir/Dustpan" "$app/Contents/MacOS/Dustpan"
cp -R "$bin_dir/dustpan_Dustpan.bundle" "$app/Contents/Resources/"
cp Sources/Dustpan/Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
# The space watch helper, its strings and its launch agent (registered by the app, never by this script).
cp "$bin_dir/SpaceWatch" "$app/Contents/MacOS/dustpan-space-watch"
cp -R "$bin_dir/dustpan_SpaceWatch.bundle" "$app/Contents/Resources/"
cp packaging/launchd/io.github.arshev.dustpan.space-watch.plist "$app/Contents/Library/LaunchAgents/"

write_info_plist "$app" "$version" "$build"

echo "Built $app"
