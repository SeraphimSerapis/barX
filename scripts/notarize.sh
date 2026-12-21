#!/usr/bin/env bash
# Submits build/BarX.app to Apple's notary service, staples the ticket, and verifies.
#
# Requires a stored notarytool keychain profile passed as NOTARY_PROFILE or arg 1.
# Example setup:
#   xcrun notarytool store-credentials "barx-notary" --apple-id ... --team-id ...
# Usage:
#   NOTARY_PROFILE=barx-notary ./scripts/notarize.sh
#   ./scripts/notarize.sh barx-notary
set -euo pipefail

cd "$(dirname "$0")/.."

profile="${1:-${NOTARY_PROFILE:-}}"
if [[ -z "$profile" ]]; then
    echo "Usage: NOTARY_PROFILE=<profile> $0  (or pass <profile> as first argument)" >&2
    exit 1
fi

app="build/BarX.app"
if [[ ! -d "$app" ]]; then
    echo "Error: $app not found. Run ./scripts/build-app.sh first." >&2
    exit 1
fi

codesign --verify --deep --strict "$app"
sig_info="$(codesign -dv --verbose=4 "$app" 2>&1)"
if ! printf '%s\n' "$sig_info" | grep -q 'Authority=Developer ID Application:'; then
    echo "Error: $app is not signed with a Developer ID Application identity." >&2
    exit 1
fi
if ! printf '%s\n' "$sig_info" | grep -qE 'flags=.*\bruntime\b'; then
    echo "Error: $app is missing Hardened Runtime (--options runtime)." >&2
    exit 1
fi

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/barx-notarize.XXXXXX")"
zip="$tmp_dir/BarX.zip"
cleanup() {
    rm -rf "$tmp_dir"
}
trap cleanup EXIT

ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"
xcrun notarytool submit "$zip" --keychain-profile "$profile" --wait
xcrun stapler staple "$app"
spctl --assess --type execute --verbose=4 "$app"
echo "Notarized and stapled $app"
