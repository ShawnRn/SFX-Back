#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
create_dmg="${SFXBACK_CREATE_DMG:-create-dmg}"
if (( $# > 1 )); then
    printf 'Usage: %s [path/to/SFX Back.app]\n' "$0" >&2
    exit 2
fi

if ! help="$("$create_dmg" --help 2>&1)" || [[ "$help" != *--background* ]]; then
    printf '%s\n' 'Use create-dmg from https://github.com/create-dmg/create-dmg (not the npm CLI).' >&2
    printf '%s\n' 'Set SFXBACK_CREATE_DMG to its executable path if both are installed.' >&2
    exit 1
fi

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/sfxback-package.XXXXXX")"
trap 'rm -rf "$work_dir"' EXIT
app="${1:-$work_dir/Build/Products/Release/SFX Back.app}"

if (( $# == 0 )); then
    xcodebuild -project "$project_dir/SFXBack.xcodeproj" -scheme SFXBack \
        -configuration Release -destination 'platform=macOS,arch=arm64' \
        -derivedDataPath "$work_dir" build -quiet
fi

info="$app/Contents/Info.plist"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info")" == com.shawnrain.sfxback ]]
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info")"
executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$info")"
architectures="$(xcrun lipo -archs "$app/Contents/MacOS/$executable")"
codesign --verify --strict "$app"

name="SFX-Back-$version-${architectures// /-}.dmg"
stage="$work_dir/stage"
mkdir -p "$stage" "$project_dir/dist"
ditto "$app" "$stage/SFX Back.app"

# Finder's outer bounds include its title bar and optional path/status area.
"$create_dmg" \
    --volname "SFX Back" \
    --window-pos 160 140 \
    --window-size 640 460 \
    --background "$project_dir/Packaging/dmg-background.tiff" \
    --icon-size 105 \
    --text-size 13 \
    --icon "SFX Back.app" 176 206 \
    --hide-extension "SFX Back.app" \
    --app-drop-link 464 206 \
    --no-internet-enable \
    "$work_dir/$name" "$stage"

hdiutil verify "$work_dir/$name"
mv -f "$work_dir/$name" "$project_dir/dist/$name"
printf '\n%s\n' "$project_dir/dist/$name"
