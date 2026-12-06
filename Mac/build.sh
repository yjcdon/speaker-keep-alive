#!/bin/bash
set -euo pipefail

source_dir="$(cd -- "$(dirname -- "$0")" && pwd)"
assets="$source_dir/../Windows/assets"
build_dir="$source_dir/.build"
app="$build_dir/SpeakerKeepAlive.app"
resources="$app/Contents/Resources"
iconset="$build_dir/SpeakerKeepAlive.iconset"
mkdir -p "$app/Contents/MacOS" "$resources" "$iconset"

for arch in arm64 x86_64; do
    xcrun swiftc -swift-version 6 -target "$arch-apple-macos14.0" -O -warnings-as-errors \
        -o "$build_dir/SpeakerKeepAlive-$arch" "$source_dir"/*.swift
done
xcrun lipo -create "$build_dir/SpeakerKeepAlive-arm64" "$build_dir/SpeakerKeepAlive-x86_64" \
    -output "$app/Contents/MacOS/SpeakerKeepAlive"

app_icon="$build_dir/speaker.png"
sips -s format png "$assets/speaker.ico" --out "$app_icon" >/dev/null
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$app_icon" --out "$iconset/icon_${size}x${size}.png" >/dev/null
    sips -z "$((size * 2))" "$((size * 2))" "$app_icon" \
        --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil --convert icns "$iconset" --output "$resources/SpeakerKeepAlive.icns"

# Keep the original speaker paths and fit them into a transparent menu bar template.
menu_icon="$build_dir/speaker-menu.svg"
{
    printf '%s\n' '<svg xmlns="http://www.w3.org/2000/svg" width="72" height="72" viewBox="1 1 22 22" fill="none" stroke="#000" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">'
    sed -n '/<path /p' "$assets/speaker-silver.svg"
    printf '%s\n' '</svg>'
} > "$menu_icon"
sips -s format png "$menu_icon" --out "$resources/speaker-menu.png" >/dev/null
cp "$assets/tabler-icons-LICENSE.txt" "$resources/"
cp "$source_dir/Info.plist" "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
