#!/bin/bash
# Build the native client without modifying the SDK or loading account data.
set -euo pipefail
cd "$(dirname "$0")"
case "${1:-app}" in
    app|dmg|preview|check) ;;
    *) echo "Use app, dmg, check or preview" >&2; exit 2 ;;
esac
out="${OUTPUT_DIR:-$PWD/build}"
mkdir -p "$out"
out=$(cd "$out" && pwd)
work=$(mktemp -d /private/tmp/usque-native.XXXXXX)
trap 'rm -rf "$work"' EXIT
sdk=$(xcrun --sdk macosx --show-sdk-path)
include="$(xcode-select -p)/usr/include/swift"
# Some standalone 27.x command line tools ship the new SwiftUI @State
# interface without its compiler plug-in. Respect an explicit SDKROOT.
if [[ "$sdk" == /Library/Developer/CommandLineTools/* && -d "$(dirname "$sdk")/MacOSX26.sdk" &&
      ! -f "$(xcode-select -p)/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib" ]] &&
    grep -q 'macro State()' "$sdk/System/Library/Frameworks/SwiftUICore.framework/Modules/SwiftUICore.swiftmodule/arm64e-apple-macos.swiftinterface" 2>/dev/null; then
    sdk="$(dirname "$sdk")/MacOSX26.sdk"
fi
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
# One vector source for GitHub, the Dock and the in-app sidebar.
make_icon() {
    local icons="$work/AppIcon.iconset" size
    mkdir "$icons"
    sips -s format png Resources/Usque.svg --out "$work/logo.png" >/dev/null
    for size in 16 32 128 256 512; do
        sips -Z "$size" "$work/logo.png" --out "$icons/icon_${size}x${size}.png" >/dev/null
        sips -Z "$((size * 2))" "$work/logo.png" --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
    done
    iconutil -c icns "$icons" -o "$work/AppIcon.icns"
}

plutil -lint Resources/*.lproj/Localizable.strings Resources/*.lproj/InfoPlist.strings
if [[ "${1:-app}" == preview || "${1:-app}" == check ]]; then
    cp -R Resources/*.lproj Resources/TrayLogo.svg Resources/RouteAtlas.json "$work/"
fi
if [[ "${1:-app}" == preview ]]; then
    make_icon
    swiftc "${flags[@]}" -j 4 -D UI_CHECK Sources/*.swift Tests/Render.swift -o "$work/render"
    if [[ "${USQUE_PREVIEW_LANGUAGE:-}" == all ]]; then
        for resource in Resources/*.lproj; do
            lang=$(basename "$resource" .lproj)
            mkdir -p "$out/$lang"
            "$work/render" "$out/$lang" "$work/AppIcon.icns" "$lang"
        done
    else
        "$work/render" "$out" "$work/AppIcon.icns" "${USQUE_PREVIEW_LANGUAGE:-system}"
    fi
    exit 0
fi

if [[ -n "${USQUE_APP:-}" ]]; then
    src="$USQUE_APP/Contents"
else
    src="$work/native"
    target="${CARGO_TARGET_DIR:-$PWD/../../target}"
    export MACOSX_DEPLOYMENT_TARGET=13.0
    # Stripping build-time proc macros can leave a misaligned LINKEDIT pool on
    # newer macOS. Keep the normal release strip setting for shipped binaries.
    export CARGO_PROFILE_RELEASE_BUILD_OVERRIDE_STRIP="${CARGO_PROFILE_RELEASE_BUILD_OVERRIDE_STRIP:-none}"
    cargo build --locked --release --target aarch64-apple-darwin --target-dir "$target" \
        -p usque-engine -p usque-agent
    mkdir -p "$src/MacOS" "$src/Helpers"
    for part in MacOS/usque-engine Helpers/usque-agent; do
        cp "$target/aarch64-apple-darwin/release/${part##*/}" "$src/$part"
        codesign --force --timestamp=none --sign - "$src/$part"
    done
fi
for part in MacOS/usque-engine Helpers/usque-agent; do
    lipo "$src/$part" -verify_arch arm64
    codesign --verify --strict "$src/$part"
done

if [[ "${1:-app}" == check ]]; then
    swiftc "${flags[@]}" -warnings-as-errors -typecheck Sources/*.swift
    files=()
    for file in Sources/*.swift; do
        [[ "$file" == Sources/App.swift ]] || files+=("$file")
    done
    swiftc "${flags[@]}" -j 4 "${files[@]}" Tests/Integration.swift Tests/Languages.swift Tests/MonitorChecks.swift \
        Tests/TrafficHistoryChecks.swift Tests/RouteChecks.swift Tests/OriginChecks.swift -o "$work/integration"
    "$work/integration" "$src/MacOS/usque-engine"
    if [[ -n "${USQUE_READ_ONLY_SOCKET:-}" ]]; then
        swiftc "${flags[@]}" Sources/{Engine,Wire,Localization}.swift Tests/Smoke.swift -o "$work/smoke"
        "$work/smoke" "$USQUE_READ_ONLY_SOCKET"
    fi
    exit 0
fi
make_icon
app="$work/stage/Usque Native.app"
contents="$app/Contents"
mkdir -p "$contents"/{MacOS,Helpers,Resources}
plutil -lint Info.plist
cp Info.plist "$contents/"
cp -R Resources/*.lproj Resources/TrayLogo.svg Resources/RouteAtlas.json "$contents/Resources/"
cp "$work/AppIcon.icns" "$contents/Resources/"
cp ../../LICENSE.md "$contents/Resources/"
for part in MacOS/usque-engine Helpers/usque-agent; do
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
