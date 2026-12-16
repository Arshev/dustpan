#!/bin/bash
# Shared helpers for building dustpan.app. Source this file; it has no side effects.

# read_version <file>: prints the trimmed MAJOR.MINOR.PATCH version from the file,
# or reports "VERSION must be MAJOR.MINOR.PATCH" on stderr and returns 1.
read_version() {
    local version
    version=$(tr -d '[:space:]' < "$1" 2>/dev/null || true)
    if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "VERSION must be MAJOR.MINOR.PATCH" >&2
        return 1
    fi
    echo "$version"
}

# write_info_plist <app> <version> <build>: writes <app>/Contents/Info.plist.
write_info_plist() {
    local app=$1 version=$2 build=$3
    cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>Dustpan</string>
    <key>CFBundleIdentifier</key>
    <string>io.github.arshev.dustpan</string>
    <key>CFBundleName</key>
    <string>dustpan</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleShortVersionString</key>
    <string>$version</string>
    <key>CFBundleVersion</key>
    <string>$build</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleLocalizations</key>
    <array>
        <string>en</string>
        <string>ru</string>
    </array>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST
}
