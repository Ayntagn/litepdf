#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root"
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$root/.build/ModuleCache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-$CLANG_MODULE_CACHE_PATH}"
mkdir -p "$CLANG_MODULE_CACHE_PATH" "$root/dist"
stage=$(mktemp -d "$root/dist/.LitePDF-build.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

build_flags=(
    --disable-sandbox --cache-path "$root/.build/pm-cache" --config-path "$root/.build/pm-config"
    --security-path "$root/.build/pm-security" --arch arm64 -c release -debug-info-format none
    -Xswiftc -warnings-as-errors
)
xcrun swift build "${build_flags[@]}" --product LitePDF
products=$(xcrun swift build "${build_flags[@]}" --show-bin-path)
app="$stage/LitePDF.app"
contents="$app/Contents"
binary="$contents/MacOS/LitePDF"
destination="$root/dist/LitePDF.app"
mkdir -p "$contents/MacOS" "$contents/Resources"
install -m 755 "$products/LitePDF" "$binary"
if codesign --display "$binary" >/dev/null 2>&1; then
    codesign --remove-signature "$binary"
fi
xcrun strip -x "$binary"

xcrun swiftc -swift-version 6 -warnings-as-errors -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
    "$root/scripts/BuildSupport.swift" -o "$stage/build-support"
"$stage/build-support" assets "$stage"
icon="$contents/Resources/AppIcon.icns"
if ! iconutil -c icns -o "$icon" "$stage/AppIcon.iconset" 2>"$stage/iconutil.log"; then
    # Some headless installations reject even a system iconset when packing it.
    echo "Using Image I/O to pack the iconset."
    "$stage/build-support" pack-icon "$stage/AppIcon.iconset" "$icon"
fi
iconutil -c iconset -o "$stage/checked.iconset" "$icon"
for png in "$stage/AppIcon.iconset/"*.png; do
    [[ -s "$stage/checked.iconset/${png##*/}" ]]
done
cat > "$contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIdentifier</key><string>dev.litepdf.app</string>
    <key>CFBundleName</key><string>LitePDF</string>
    <key>CFBundleDisplayName</key><string>LitePDF</string>
    <key>CFBundleExecutable</key><string>LitePDF</string>
    <key>CFBundleShortVersionString</key><string>1.0.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>PDF Document</string>
            <key>CFBundleTypeRole</key><string>Editor</string>
            <key>LSItemContentTypes</key><array><string>com.adobe.pdf</string></array>
        </dict>
    </array>
</dict>
</plist>
PLIST

plutil -lint "$contents/Info.plist"
file "$binary"
if [[ "$(xcrun lipo -archs "$binary")" != arm64 ]]; then
    echo "Expected an arm64 executable." >&2
    exit 1
fi
dependencies=$(xcrun otool -L "$binary")
printf '%s\n' "$dependencies"
printf '%s\n' "$dependencies" | awk '
    NR > 1 && $1 !~ /^\/(System\/Library|usr\/lib)\// { print "Unexpected dependency " $1 > "/dev/stderr"; bad=1 }
    END { exit (bad || NR < 2) }
'
codesign --force --deep --sign - "$app"
codesign --verify --strict --verbose=2 "$app"

smoke_check() {
    local output status
    output=$("$1/Contents/MacOS/LitePDF" --smoke-check "$stage/smoke.pdf") || {
        status=$?
        printf 'Smoke check exited %s for %s\n' "$status" "$1" >&2
        return "$status"
    }
    printf '%s\n' "$output"
    [[ "$output" == "smoke-check passed pages=3 outlineNodes=2 thumbnails=3" ]]
}
smoke_check "$app"
binary_bytes=$(stat -f %z "$binary")
bundle_bytes=$(find "$app" -type f -exec stat -f %z {} + | awk '{ sum += $1 } END { print sum }')
"$stage/build-support" publish "$app" "$destination"
if ! smoke_check "$destination"; then
    if [[ -d "$app" ]]; then
        "$stage/build-support" publish "$app" "$destination"
    else
        mv "$destination" "$app"
    fi
    echo "The packaged executable failed its smoke check." >&2
    exit 1
fi
printf 'Built %s\nBundle files %s bytes\nExecutable %s bytes\n' "$destination" "$bundle_bytes" "$binary_bytes"
