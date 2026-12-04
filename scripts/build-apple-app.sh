#!/usr/bin/env bash
# Builds the Apple TV app (tvos) or the iPhone and iPad app (ios) as an unsigned IPA,
# .build/MysticTV-unsigned.ipa or .build/MysticMobile-unsigned.ipa: the engine for that
# platform, then Apps/Mystic through XcodeGen and xcodebuild. A sideloading tool (ATVLoadly or
# Sideloadly for Apple TV; SideStore, AltStore, Sideloadly or plumesign for iPhone and iPad)
# signs it with your Apple ID when it installs it. To run it from Xcode instead, open the
# generated Apps/Mystic/MysticApps.xcodeproj, pick your team and a unique bundle identifier.
# Needs Xcode with that platform's SDK, XcodeGen (brew install xcodegen), rustup and CMake.
set -euo pipefail

cd "$(dirname "$0")/.."
case "${1:-}" in
    tvos) target=MysticTV;sdk=appletvos;destination='generic/platform=tvOS' ;;
    ios) target=MysticMobile;sdk=iphoneos;destination='generic/platform=iOS' ;;
    *) printf 'usage: %s tvos|ios\n' "$0" >&2; exit 64 ;;
esac
command -v xcodegen >/dev/null || { echo "XcodeGen is needed: brew install xcodegen" >&2; exit 1; }
# Package.swift links the release engine on iOS and tvOS, whatever the app's configuration.
bash "scripts/build-engine-$1.sh"
(cd Apps/Mystic && xcodegen generate --quiet)
xcodebuild -project Apps/Mystic/MysticApps.xcodeproj -scheme "$target" -configuration Release \
    -destination "$destination" -derivedDataPath ".build/$1" CODE_SIGNING_ALLOWED=NO \
    MYSTIC_BUILD="$(git rev-parse --short=7 HEAD 2>/dev/null || echo dev)" build

app=".build/$1/Build/Products/Release-$sdk/$target.app"
[ -d "$app" ] || { echo "missing $app" >&2; exit 1; }
ipa=".build/$target-unsigned.ipa" work=".build/$1-ipa"
rm -rf "$work" "$ipa" && mkdir -p "$work/Payload"
cp -R "$app" "$work/Payload/"
(cd "$work" && zip -qry "../$target-unsigned.ipa" Payload)
echo "   $(du -h "$ipa" | cut -f1) $ipa"
