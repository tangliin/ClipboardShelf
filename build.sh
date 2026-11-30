#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
output_dir=${1:-"$PWD/build"}
mkdir -p "$output_dir"
output_dir=$(cd "$output_dir" && pwd)
stage=$(mktemp -d "$output_dir/.build.XXXXXXXX")
bundle="$stage/拾贴.app"
target="$output_dir/拾贴.app"
lock="$output_dir/.build.lock"

if ! shlock -f "$lock" -p "$$"; then
    rmdir "$stage"
    echo "Another build is writing to $output_dir" >&2
    exit 1
fi
cleanup() {
    if [[ -e "$stage/previous.app" && ! -e "$target" ]]; then
        mv "$stage/previous.app" "$target"
    fi
    rm -rf "$stage"
    rm -f "$lock"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
minimum=$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' Info.plist)
executable="$bundle/Contents/MacOS/ClipboardShelf"
for arch in arm64 x86_64; do
    xcrun swiftc -swift-version 5 -target "$arch-apple-macos$minimum" -O \
        Sources/*.swift -lsqlite3 -o "$stage/ClipboardShelf-$arch"
done
xcrun lipo -create "$stage/ClipboardShelf-arm64" "$stage/ClipboardShelf-x86_64" -output "$executable"
xcrun lipo "$executable" -verify_arch arm64 x86_64
cp -X Info.plist "$bundle/Contents/Info.plist"
xcrun swift Tools/MakeIcon.swift "$stage/ClipboardShelf.iconset"
iconutil -c icns "$stage/ClipboardShelf.iconset" -o "$bundle/Contents/Resources/ClipboardShelf.icns"
codesign --force --sign - --timestamp=none "$bundle"
codesign --verify --strict --all-architectures "$bundle"

if [[ -e "$target" ]]; then
    mv "$target" "$stage/previous.app"
fi
mv "$bundle" "$target"
echo "$target"
