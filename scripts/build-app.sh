#!/usr/bin/env bash
# Builds build/BarX.app for Apple Silicon with both BarX and barx binaries.
#
# Signing priority:
#   1. CODESIGN_IDENTITY when explicitly set
#   2. First "Developer ID Application:" identity in the keychain
#   3. First "Apple Development:" identity in the keychain
#   4. Ad-hoc "-" fallback
#
# A stable identity matters because macOS ties Accessibility permission to the
# signature, and every ad-hoc rebuild looks like a new app.
set -euo pipefail

cd "$(dirname "$0")/.."

configuration="${CONFIGURATION:-release}"
swift build -c "$configuration" --arch arm64
bin_dir="$(swift build -c "$configuration" --arch arm64 --show-bin-path)"
app_binary="$bin_dir/BarX"
cli_binary="$bin_dir/BarXCLI"

if [[ ! -f Resources/AppIcon.icns || scripts/make-icon.swift -nt Resources/AppIcon.icns ]]; then
    swift scripts/make-icon.swift
fi

app="build/BarX.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
cp "$app_binary" "$app/Contents/MacOS/BarX"
cp "$cli_binary" "$app/Contents/Helpers/barx"
chmod +x "$app/Contents/MacOS/BarX" "$app/Contents/Helpers/barx"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp Resources/Info.plist "$app/Contents/Info.plist"

identity="${CODESIGN_IDENTITY:-}"
if [[ -z "$identity" ]]; then
    identity="$(security find-identity -v -p codesigning 2>/dev/null \
        | awk -F'"' '/Developer ID Application:/ { print $2; exit }' || true)"
fi
if [[ -z "$identity" ]]; then
    identity="$(security find-identity -v -p codesigning 2>/dev/null \
        | awk -F'"' '/Apple Development:/ { print $2; exit }' || true)"
fi
identity="${identity:--}"

sign_flags=(--force)
if [[ "$identity" == "Developer ID Application:"* || "${CODESIGN_HARDENED:-0}" == "1" ]]; then
    sign_flags+=(--options runtime --timestamp --entitlements Resources/BarX.entitlements)
fi

# Sign inside-out: helper CLI binary first, then the outer app bundle.
codesign "${sign_flags[@]}" --sign "$identity" "$app/Contents/Helpers/barx"
codesign "${sign_flags[@]}" --sign "$identity" "$app"
codesign --verify --deep --strict "$app"

# Print only the identity category prefix to avoid exposing Team IDs or hashes.
if [[ "$identity" == "-" ]]; then
    identity_label="ad-hoc"
elif [[ "$identity" == "Developer ID Application:"* ]]; then
    identity_label="Developer ID Application"
elif [[ "$identity" == "Apple Development:"* ]]; then
    identity_label="Apple Development"
else
    identity_label="custom identity"
fi

echo "Built $app (signed with: $identity_label)"
