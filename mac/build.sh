#!/bin/bash
# Build an ad hoc signed native bundle for the current Mac.
# LEAFLINK_ARCHS="arm64 x86_64" builds a universal one (used by mac/package.sh).
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
dest=${1:-"$root/build/LeafLink.app"}
if [[ $# -gt 1 || "$dest" != *.app || "$dest" == *$'\n'* ]]; then
    echo '用法：bash mac/build.sh [输出位置/LeafLink.app]' >&2
    exit 2
fi
[[ "$dest" == /* ]] || dest="$PWD/$dest"
if [[ -e "$dest" || -L "$dest" ]]; then
    echo "输出位置已有文件，请更换位置或移走旧版本。$dest" >&2
    exit 1
fi

mkdir -p "$(dirname "$dest")"
stage=$(mktemp -d "$(dirname "$dest")/.leaflink-build.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
app="$stage/LeafLink.app"
resources="$app/Contents/Resources"
mkdir -p "$resources" "$app/Contents/MacOS"
cp -X "$root/leaflink.py" "$root/demo.py" "$resources/"
# Optional offline preview. Build from the same source the demo synchronizes.
if command -v tectonic >/dev/null 2>&1 && [[ -x /usr/bin/sandbox-exec ]]; then
    /usr/bin/python3 -IB "$root/demo.py" --export-tex "$stage/sample"
    # Tectonic may request an initial bundle index even with --only-cached.
    if (cd "$stage/sample" && TZ=UTC SOURCE_DATE_EPOCH=0 /usr/bin/sandbox-exec \
            -p '(version 1) (allow default) (deny network*)' tectonic --only-cached --untrusted main.tex) \
            >"$stage/preview.log" 2>&1 \
            && [[ -s "$stage/sample/main.pdf" ]]; then
        cp -X "$stage/sample/main.pdf" "$resources/sample.pdf"
    else
        echo '离线编译示例失败，可能缺少宏包缓存。将保留示例同步功能。' >&2
    fi
else
    echo '缺少 Tectonic 或系统网络沙箱，跳过示例 PDF。示例同步仍可使用。' >&2
fi
cp -X "$root/mac/Translations.json" "$resources/"
cp -RX "$root/mac/"*.lproj "$resources/"
cp -X "$root/mac/Info.plist" "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"

binaries=()
for arch in ${LEAFLINK_ARCHS:-$(uname -m)}; do
    swiftc -parse-as-library -O -target "$arch-apple-macosx13.0" \
        "$root/mac/Language.swift" "$root/mac/LeafLink.swift" "$root/mac/Library.swift" "$root/mac/FileScope.swift" "$root/mac/Typeset.swift" -o "$stage/LeafLink-$arch"
    binaries+=("$stage/LeafLink-$arch")
done
if [[ ${#binaries[@]} -eq 1 ]]; then
    mv "${binaries[0]}" "$app/Contents/MacOS/LeafLink"
else
    lipo -create "${binaries[@]}" -output "$app/Contents/MacOS/LeafLink"
fi
swift "$root/mac/Icon.swift" "$stage/LeafLink.iconset"
iconutil -c icns "$stage/LeafLink.iconset" -o "$resources/LeafLink.icns"
# iCloud may place Finder metadata on an app created inside Documents.
xattr -d com.apple.FinderInfo "$app" 2>/dev/null || true
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict "$app"
mv "$app" "$dest"
printf '已构建 %s\n' "$dest"
