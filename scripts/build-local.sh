#!/bin/bash
# Builds Awayke.app signed with your own certificate, into build/.
#
# macOS records the signature of the privileged helper it first registers. An
# unsigned (ad-hoc) build changes signature with every change to the helper,
# and macOS then refuses to start it. A certificate keeps the signature stable.
#
# AWAYKE_SIGN_IDENTITY: a name or hash from `security find-identity -v -p
# codesigning`. Defaults to the first Apple Development certificate.
set -euo pipefail
cd "$(dirname "$0")/.."

identity="${AWAYKE_SIGN_IDENTITY:-$(security find-identity -v -p codesigning \
    | awk '/"Apple Development/ { print $2; exit }')}"
if [ -z "$identity" ]; then
    echo "No Apple Development certificate. Set AWAYKE_SIGN_IDENTITY." >&2
    exit 1
fi

xcodebuild -project Awayke.xcodeproj -scheme Awayke -configuration Release \
    -derivedDataPath build ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
    CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO OTHER_CODE_SIGN_FLAGS="--options=runtime" \
    -quiet

app=build/Build/Products/Release/Awayke.app
# Inside out: the helper first, then the app that seals it.
for target in "$app/Contents/MacOS/daemonphantom.Awayke.Helper" "$app"; do
    codesign --force --sign "$identity" --options runtime --timestamp=none \
        --preserve-metadata=identifier,entitlements "$target"
done
codesign --verify --deep --strict "$app"
echo "Built $app"
