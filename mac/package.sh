#!/bin/bash
# Build the universal app and pack it as a release does:
#   build/release/LeafLink-<version>-macOS-universal.zip and its .sha256
# Then unpack the ZIP and check the app inside. Nothing is published.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
out="$root/build/release"
plist() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Info.plist"; }
version=$(plist "$root/mac" CFBundleShortVersionString)
zip="LeafLink-$version-macOS-universal.zip"

mkdir -p "$out"
stage=$(mktemp -d "$out/.package.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
LEAFLINK_ARCHS="arm64 x86_64" bash "$root/mac/build.sh" "$stage/LeafLink.app"
ditto -c -k --norsrc --keepParent "$stage/LeafLink.app" "$stage/$zip"

ditto -x -k "$stage/$zip" "$stage/check"
app="$stage/check/LeafLink.app"
codesign --verify --strict --all-architectures "$app"
archs=" $(lipo -archs "$app/Contents/MacOS/LeafLink") "
[[ "$archs" == *" arm64 "* && "$archs" == *" x86_64 "* ]]
[[ $(plist "$app/Contents" CFBundleShortVersionString) == "$version" ]]
[[ $(plist "$app/Contents" CFBundleVersion) == $(plist "$root/mac" CFBundleVersion) ]]
cmp "$root/leaflink.py" "$app/Contents/Resources/leaflink.py"

(cd "$stage" && shasum -a 256 "$zip" > "$zip.sha256")
mv -f "$stage/$zip" "$stage/$zip.sha256" "$out/"
printf 'Packaged %s\n' "$out/$zip"
