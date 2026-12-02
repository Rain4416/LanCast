#!/bin/bash
set -euo pipefail
src="$(cd "$(dirname "$0")" && pwd)"
root="${1:-$src/build}"
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
app="$temp/LanCast.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$src/Info.plist" "$app/Contents/Info.plist"
cp "$src/Receiver.html" "$src/ReceiverLive.js" "$src/ReceiverPlayer.js" "$src/Music.js" "$app/Contents/Resources/"
cp "$src/Artwork.applescript" "$app/Contents/Resources/"
xcrun swift "$src/DrawCover.swift" "$app/Contents/Resources/Cover.png"
xcrun swift "$src/DrawCover.swift" "$temp/icon.png" --icon
iconset="$temp/AppIcon.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$temp/icon.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
    doubled=$((size * 2))
    sips -z "$doubled" "$doubled" "$temp/icon.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
arches=(arm64 x86_64)
for arch in "${arches[@]}"; do
    go_arch=arm64
    if [ "$arch" = x86_64 ]; then go_arch=amd64; fi
    (cd "$src/rtc" && CGO_ENABLED=1 GOOS=darwin GOARCH="$go_arch" MACOSX_DEPLOYMENT_TARGET=14.4 \
        CGO_CFLAGS="-arch $arch -mmacosx-version-min=14.4" CGO_LDFLAGS="-arch $arch -mmacosx-version-min=14.4" \
        go build -mod=readonly -trimpath -buildmode=c-archive -o "$temp/rtc-$arch.a" .)
    xcrun swiftc -O -swift-version 5 -sdk "$sdk" -target "$arch-apple-macosx14.4" \
        -import-objc-header "$src/RTCBridge.h" -framework Security -framework CoreFoundation \
        "$src/Main.swift" "$src/Audio.swift" "$src/Probe.swift" "$src/Server.swift" "$src/Player.swift" "$src/RTC.swift" \
        "$temp/rtc-$arch.a" -o "$temp/LanCast-$arch"
done
licenses="$app/Contents/Resources/ThirdPartyLicenses"
mkdir -p "$licenses"
goroot="$(go env GOROOT)"
go_license="$goroot/LICENSE"
if [ ! -f "$go_license" ]; then go_license="$goroot/../LICENSE"; fi
cp "$go_license" "$licenses/Go.txt"
(cd "$src/rtc" && go list -m -f '{{if not .Main}}{{.Path}} {{.Dir}}{{end}}' all) > "$temp/modules"
while IFS=' ' read -r module directory; do
    if [ -f "$directory/LICENSE" ]; then
        cp "$directory/LICENSE" "$licenses/${module//\//_}.txt"
    fi
done < "$temp/modules"
xcrun lipo -create "$temp/LanCast-arm64" "$temp/LanCast-x86_64" -output "$app/Contents/MacOS/LanCast"
xattr -dr com.apple.FinderInfo "$app" 2>/dev/null || true
codesign --force --sign - "$app"
codesign --verify --strict "$app"
mkdir -p "$root"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
ditto -c -k --keepParent --norsrc "$app" "$root/LanCast-$version-macOS.zip"
