#!/bin/bash
# Standalone, opt-in bundle. Do not add experimental services to daily releases.
set -euo pipefail
cd "$(dirname "$0")/.."
identity="${SIGN_IDENTITY:-SpaceHelper Local Signing}"
if [[ "$identity" == "-" ]]; then
    echo "The monitor pilot requires a certificate for mutual XPC authentication." >&2
    exit 1
fi
config="${CONFIGURATION:-release}"
for product in space-helper-monitor space-helper-privileged space-helper-pilot; do
    swift build -c "$config" --product "$product"
done
base=com.spacehelper.MonitorPilot
mkdir -p build
stage="$(mktemp -d "$PWD/build/pilot.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
bundle="$stage/Space Helper Monitor Pilot.app"
contents="$bundle/Contents"
mkdir -p "$contents"/{MacOS,Resources,Library/{LaunchAgents,LaunchDaemons,Helpers}}
cp Sources/SpaceHelperApp/Resources/SpaceEmber.icns "$contents/Resources/"
cp Resources/SpaceHelperApp-Info.plist "$contents/Info.plist"
plutil -replace CFBundleIdentifier -string "$base" "$contents/Info.plist"
plutil -replace CFBundleExecutable -string space-helper-pilot "$contents/Info.plist"
plutil -replace CFBundleDisplayName -string "Space Helper Monitor Pilot" "$contents/Info.plist"
plutil -replace CFBundleName -string "Space Helper Monitor Pilot" "$contents/Info.plist"
plutil -remove UTExportedTypeDeclarations "$contents/Info.plist"
cp ".build/$config/space-helper-pilot" "$contents/MacOS/"
sign=(codesign --force --options runtime --timestamp=none --sign "$identity")
for role in monitor privileged; do
    id="$base.$role"
    executable="Contents/Library/Helpers/space-helper-$role"
    cp ".build/$config/space-helper-$role" "$bundle/$executable"
    "${sign[@]}" --identifier "$id" "$bundle/$executable"
    category=LaunchAgents
    if [[ "$role" == privileged ]]; then category=LaunchDaemons; fi
    plist="$contents/Library/$category/$id.plist"
    python3 Scripts/monitor_service.py "$bundle" "$base" "$role"
    plutil -lint "$plist"
done
"${sign[@]}" "$bundle"
codesign --verify --deep --strict --verbose=2 "$bundle"
dest="${MONITOR_PILOT_DEST:-$PWD/build/Space Helper Monitor Pilot.app}"
if [[ -e "$dest" ]]; then
    echo "Existing pilot retained. Move it aside after stopping its services before repackaging." >&2
    exit 1
fi
mv "$bundle" "$dest"
printf '%s\n' "$dest"
