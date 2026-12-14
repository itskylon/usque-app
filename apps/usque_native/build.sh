#!/bin/bash
# No global SDK edits, no dependencies, no account data in the bundle.
set -euo pipefail
cd "$(dirname "$0")"
src="${USQUE_APP:-/Applications/Usque KnWork 0.4.0.app}/Contents"
out="${OUTPUT_DIR:-$PWD/build}"
mkdir -p "$out"
out=$(cd "$out" && pwd)
work=$(mktemp -d /private/tmp/usque-native.XXXXXX)
trap 'rm -rf "$work"' EXIT
sdk=$(xcrun --sdk macosx --show-sdk-path)
include="$(xcode-select -p)/usr/include/swift"
flags=(-swift-version 5 -target arm64-apple-macosx13.0 -parse-as-library -module-cache-path "$out/modules")
if [[ -f "$include/module.modulemap" && -f "$include/bridging.modulemap" ]] &&
   grep -q 'module SwiftBridging' "$include/module.modulemap" &&
   grep -q 'module SwiftBridging' "$include/bridging.modulemap"; then
    # Some CLT upgrades leave two module maps and a mismatched SwiftUI interface.
    touch "$work/empty.modulemap"
    printf '{"version":0,"roots":[{"type":"file","name":"%s/module.modulemap","external-contents":"%s/empty.modulemap"}]}' "$include" "$work" > "$work/overlay.json"
    flags+=(-vfsoverlay "$work/overlay.json")
    if [[ -d "$(xcode-select -p)/SDKs/MacOSX15.4.sdk" ]]; then
        sdk="$(xcode-select -p)/SDKs/MacOSX15.4.sdk"
    fi
fi
flags+=(-sdk "${SDKROOT:-$sdk}")
case "${1:-app}" in
    check)
        swiftc "${flags[@]}" -warnings-as-errors -typecheck Sources/*.swift
        files=()
        for file in Sources/*.swift; do
            [[ "$file" == Sources/App.swift ]] || files+=("$file")
        done
        swiftc "${flags[@]}" "${files[@]}" Tests/Integration.swift -o "$work/integration"
        "$work/integration" "$src/MacOS/usque-engine"
        if [[ -n "${USQUE_READ_ONLY_SOCKET:-}" ]]; then
            swiftc "${flags[@]}" Sources/{Engine,Wire}.swift Tests/Smoke.swift -o "$work/smoke"
            "$work/smoke" "$USQUE_READ_ONLY_SOCKET"
        fi
        exit 0 ;;
    preview)
        swiftc "${flags[@]}" -D UI_CHECK Sources/*.swift Tests/Render.swift -o "$work/render"
        "$work/render" "$out" "$src/Resources/AppIcon.icns"
        exit 0 ;;
    app|dmg) ;;
    *) echo "Use app, dmg, check or preview" >&2; exit 2 ;;
esac
app="$work/stage/Usque Native.app"
contents="$app/Contents"
mkdir -p "$contents"/{MacOS,Helpers,Resources}
plutil -lint Info.plist
cp Info.plist "$contents/"
cp "$src/Resources/AppIcon.icns" "$contents/Resources/"
cp ../../LICENSE.md "$contents/Resources/"
for part in MacOS/usque-engine Helpers/usque-agent; do
    codesign --verify --strict "$src/$part"
    cp -p "$src/$part" "$contents/$part"
done
swiftc "${flags[@]}" -O -whole-module-optimization Sources/*.swift -o "$contents/MacOS/UsqueNative"
codesign --force --timestamp=none --sign - "$app"
codesign --verify --deep --strict "$app"
cmp "$src/MacOS/usque-engine" "$contents/MacOS/usque-engine"
cmp "$src/Helpers/usque-agent" "$contents/Helpers/usque-agent"
if [[ "${1:-}" == dmg ]]; then
    ln -s /Applications "$work/stage/Applications"
    hdiutil create -quiet -fs HFS+ -volname 'Usque Native' -srcfolder "$work/stage" -format UDZO "$work/native.dmg"
    hdiutil verify -quiet "$work/native.dmg"
    mv "$work/native.dmg" "$out/Usque-KnWork-Native-0.4.0-arm64.dmg"
fi
if [[ -d "$out/Usque Native.app" ]]; then
    [[ "$(plutil -extract CFBundleIdentifier raw "$out/Usque Native.app/Contents/Info.plist")" == com.itskylon.usque.native ]]
    mv "$out/Usque Native.app" "$work/previous.app"
fi
mv "$app" "$out/Usque Native.app"
echo "$out/Usque Native.app"
