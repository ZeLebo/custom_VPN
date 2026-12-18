#!/bin/sh
set -eu
cd "$(dirname "$0")"

OUT="$PWD/build/native-client"
APP="$OUT/CustomVPN Native Dev.app"
CORE=${CUSTOMVPN_CORE:-"$PWD/libclash/macos/FlClashCore"}
if [ -z "${CUSTOMVPN_CORE:-}" ]; then
    version=$(awk '$1 == "github.com/metacubex/mihomo" {print $2; exit}' core/go.mod)
    test -n "$version"
    mkdir -p "$(dirname "$CORE")"
    (cd core && CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 go build -mod=readonly \
        -trimpath -buildvcs=false -tags=with_gvisor \
        -ldflags="-w -s -X github.com/metacubex/mihomo/constant.Version=$version" -o "$CORE" .)
fi
if [ ! -x "$CORE" ] || [ -u "$CORE" ] || [ -g "$CORE" ]; then
    printf '%s\n' 'Expected an unprivileged arm64 core executable.' >&2
    exit 1
fi

swift build --package-path macos --scratch-path "$OUT/swift" -c release --product CustomVPNNative \
    -Xswiftc -file-prefix-map -Xswiftc "$PWD=." -Xswiftc -gnone -Xlinker -S
BIN=$(swift build --package-path macos --scratch-path "$OUT/swift" -c release --show-bin-path)
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/CustomVPNNative" "$APP/Contents/MacOS/CustomVPNNative"
xcrun strip -S "$APP/Contents/MacOS/CustomVPNNative"
cp "$CORE" "$APP/Contents/MacOS/FlClashCore"
chmod 755 "$APP/Contents/MacOS/FlClashCore"
mkdir -p "$APP/Contents/Resources/GeoData"
for file in GeoSite.dat GeoIP.dat geoip.metadb ASN.mmdb; do
    test -s "assets/data/$file"
    cp "assets/data/$file" "$APP/Contents/Resources/GeoData/$file"
done
cp macos/NativeClient/AppInfo.plist "$APP/Contents/Info.plist"
xcrun actool --compile "$APP/Contents/Resources" --platform macosx --minimum-deployment-target 12.0 \
    --target-device mac --app-icon AppIcon --output-partial-info-plist "$OUT/asset-info.plist" \
    macos/Runner/Assets.xcassets
test -s "$APP/Contents/Resources/AppIcon.icns"
codesign --verify --strict "$APP/Contents/MacOS/FlClashCore" || codesign --force --sign - "$APP/Contents/MacOS/FlClashCore"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
sh ./check-bundle-paths.sh "$APP"
"$APP/Contents/MacOS/CustomVPNNative" --check-core
printf 'Built and checked %s\n' "$APP"
