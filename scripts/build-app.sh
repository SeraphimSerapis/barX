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

git_commit="$(git rev-parse --short HEAD 2>/dev/null || echo "unknown")"
if [[ "$git_commit" != "unknown" && -n "$(git status --porcelain 2>/dev/null || true)" ]]; then
    git_commit="${git_commit}-dirty"
fi
build_date="$(date -u '+%Y-%m-%d %H:%MZ')"
bundle_build="$(git rev-list --count HEAD 2>/dev/null || echo "2")"
plutil -replace CFBundleVersion -string "$bundle_build" "$app/Contents/Info.plist"
plutil -replace BarXGitCommit -string "$git_commit" "$app/Contents/Info.plist"
plutil -replace BarXBuildDate -string "$build_date" "$app/Contents/Info.plist"
short_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist" 2>/dev/null || echo "0.2.0")"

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

# Resolve explicit hashes/names against the keychain so Developer ID certs still get Hardened Runtime.
resolved_identity_name="$identity"
if [[ "$identity" != "-" && "$identity" != "Developer ID Application:"* && "$identity" != "Apple Development:"* ]]; then
    matched_name="$(security find-identity -v -p codesigning 2>/dev/null \
        | awk -v id="$identity" 'index($0, id) > 0 { sub(/.*"/, ""); sub(/".*/, ""); print; exit }' || true)"
    if [[ -n "$matched_name" ]]; then
        resolved_identity_name="$matched_name"
    fi
fi

sign_flags=(--force)
if [[ "$resolved_identity_name" == "Developer ID Application:"* || "${CODESIGN_HARDENED:-0}" == "1" ]]; then
    sign_flags+=(--options runtime --timestamp --entitlements Resources/BarX.entitlements)
fi

# Sign inside-out: helper CLI binary first, then the outer app bundle.
codesign "${sign_flags[@]}" --sign "$identity" "$app/Contents/Helpers/barx"
codesign "${sign_flags[@]}" --sign "$identity" "$app"
codesign --verify --deep --strict "$app"

# Print only the identity category prefix to avoid exposing Team IDs or hashes.
if [[ "$identity" == "-" ]]; then
    identity_label="ad-hoc"
elif [[ "$resolved_identity_name" == "Developer ID Application:"* ]]; then
    identity_label="Developer ID Application"
elif [[ "$resolved_identity_name" == "Apple Development:"* ]]; then
    identity_label="Apple Development"
else
    identity_label="custom identity"
fi

echo "Built $app ($short_version, $git_commit, signed with: $identity_label)"
