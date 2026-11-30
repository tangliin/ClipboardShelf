#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
output_dir="$PWD/build"
mkdir -p "$output_dir"
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist)
release="ClipboardShelf-$version-universal.dmg"
stage=$(mktemp -d "$output_dir/.package.XXXXXXXX")
lock="$output_dir/.package.lock"
if ! shlock -f "$lock" -p "$$"; then
    rmdir "$stage"
    echo "Another release is being packaged" >&2
    exit 1
fi
cleanup() {
    rm -rf "$stage"
    rm -f "$lock"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# Stage only a fresh app bundle and the drag-to-install destination.
bash ./build.sh "$stage/payload"
ln -s /Applications "$stage/payload/Applications"
hdiutil create -quiet -srcfolder "$stage/payload" -fs HFS+ -format UDZO \
    -volname "拾贴 $version" -nospotlight "$stage/$release"
hdiutil verify -quiet "$stage/$release"
(cd "$stage" && shasum -a 256 "$release" > "$release.sha256")
mv -f "$stage/$release" "$output_dir/$release"
mv -f "$stage/$release.sha256" "$output_dir/$release.sha256"
echo "$output_dir/$release"
echo "$output_dir/$release.sha256"
