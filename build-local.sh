#!/bin/sh
# Local arm64 build with ad-hoc signing (no Apple Developer ID, no DMG).
# Output: build/macos/Build/Products/Release/CustomVPN.app
set -eu
cd "$(dirname "$0")"

# Needs Flutter 3.41.7 and Go 1.26 on PATH, or SDK_DIR=<dir containing flutter/ and go/>
if [ -n "${SDK_DIR:-}" ]; then
    export PATH="$SDK_DIR/go/bin:$SDK_DIR/flutter/bin:$PATH"
fi
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
# proxy.golang.org is unreliable from RU; go.sum pins the hashes anyway
export GOPROXY="${GOPROXY:-https://goproxy.io,direct}"
# Optional: route downloads through a running VPN, e.g. PROXY=http://127.0.0.1:7890
if [ -n "${PROXY:-}" ]; then
    export http_proxy="$PROXY" https_proxy="$PROXY" HTTP_PROXY="$PROXY" HTTPS_PROXY="$PROXY"
fi

# OFFLINE=1: build from the local pub and Go module caches, no network
if [ -n "${OFFLINE:-}" ]; then
    export GOPROXY=off GOFLAGS=-mod=mod
fi

# Dart AOT embeds the generated plugin registrant's absolute file URI.
ROOT=$PWD
STAGE=$(mktemp -d /private/tmp/customvpn-build.XXXXXXXX)
trap 'rm -rf "$STAGE"' EXIT
rsync -a --exclude=Pods --exclude=ephemeral --exclude=.dart_tool --exclude=.build \
    arb assets core lib macos plugins zapret pubspec.yaml pubspec.lock setup.dart build.yaml "$STAGE/"
cd "$STAGE"
printf 'CODE_SIGN_IDENTITY = -\nDEVELOPMENT_TEAM =\nARCHS = arm64\n' > macos/Runner/Configs/Local.xcconfig

flutter pub get ${OFFLINE:+--offline}
dart setup.dart macos --arch arm64 --out core

CORE_VERSION=$(awk '/metacubex\/mihomo v/{print $2; exit}' core/go.mod)
APP_VERSION=$(awk '/^version:/{split($2, v, "+"); print v[1]}' pubspec.yaml)
flutter build macos --release --no-pub \
    --dart-define=APP_ENV=stable \
    --dart-define=CORE_VERSION="$CORE_VERSION" \
    --dart-define=APP_VERSION="$APP_VERSION"

APP=build/macos/Build/Products/Release/CustomVPN.app

# Embed zapret (utunws + scripts) for the Zapret tab, then reseal the bundle.
make -C zapret/nfq clean mac CC="$(xcrun -f clang)" SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
ZAPRET_OUT="$APP/Contents/Resources/zapret/Payload"
rm -rf "$ZAPRET_OUT"
mkdir -p "$(dirname "$ZAPRET_OUT")"
ditto --norsrc --noextattr zapret/payload "$ZAPRET_OUT"
cp zapret/nfq/utunws "$ZAPRET_OUT/bin/utunws"
CONTROL_OUT="$(pwd)/$ZAPRET_OUT/bin/zapret-control"
(cd zapret/control && CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 go build -trimpath -buildvcs=false -ldflags='-s -w' -o "$CONTROL_OUT" .)
codesign --force --sign - "$CONTROL_OUT"
shasum -a 256 "$CONTROL_OUT" "$ZAPRET_OUT"/*.sh "$ZAPRET_OUT"/*.plist.in "$ZAPRET_OUT"/strategies/*.conf.in "$ZAPRET_OUT"/bin/utunws "$ZAPRET_OUT"/bin/*.bin | awk '{print $1}' | shasum -a 256 | awk '{print $1}' > "$ZAPRET_OUT/CONTROL_VERSION"
chmod 755 "$ZAPRET_OUT"/*.sh "$ZAPRET_OUT/bin/utunws"
codesign --force --sign - "$ZAPRET_OUT/bin/utunws"
# Xcode can add a per-user Metal toolchain search path and debug symbols.
RUNNER="$APP/Contents/MacOS/CustomVPN"
xcrun otool -l "$RUNNER" | sed -n 's/^ *path \(\/Users\/.*\/Metal.xctoolchain\/.*\) (offset .*$/\1/p' |
    while IFS= read -r path; do xcrun install_name_tool -delete_rpath "$path" "$RUNNER"; done
xcrun strip -S "$RUNNER"
find "$APP/Contents/Frameworks" "$APP/Contents/Library" -type f -perm -100 -exec sh -ec '
    for f do
        case $(file -b "$f") in Mach-O*) xcrun strip -S "$f" ;; esac
    done
' sh {} +
codesign --force --deep --sign - "$APP"
codesign --force --sign - --entitlements macos/Runner/Release.entitlements "$APP"
codesign --verify --deep --strict "$APP"
sh "$ROOT/check-bundle-paths.sh" "$APP"
mkdir -p "$ROOT/$(dirname "$APP")"
rsync -a --delete "$APP/" "$ROOT/$APP/"
codesign --verify --deep --strict "$ROOT/$APP"
sh "$ROOT/check-bundle-paths.sh" "$ROOT/$APP"
echo "built: $ROOT/$APP"
