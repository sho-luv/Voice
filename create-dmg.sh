#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# create-dmg.sh — Build, sign, notarize, and package Voice.app as a DMG.
#
# Usage:
#   ./create-dmg.sh
#   VOICE_BUNDLE_MODELS=1 ./create-dmg.sh   # offline build with models inside (~1.4 GB)
#
# Requirements:
#   - cmake (brew install cmake) — builds the static speech engine
#   - create-dmg (brew install create-dmg)
#   - Developer ID Application certificate in Keychain (for production signing)
#   - xcrun notarytool keychain profile "voice-notarize" (for notarization — one-time setup)
#
# One-time notarization credential setup:
#   xcrun notarytool store-credentials voice-notarize \
#     --apple-id YOUR_APPLE_ID \
#     --team-id MWW7M2563A \
#     --password APP_SPECIFIC_PASSWORD
#
# Steps: with no VOICE_DMG_STEP everything runs in order, as before. The release
# workflow runs one step at a time so the signing keychain exists only around the two
# codesign steps, and no third-party tool (create-dmg) runs while it does:
#   VOICE_DMG_STEP=build      build the universal app (no signing)
#   VOICE_DMG_STEP=sign-app   sign the app (Developer ID if present)
#   VOICE_DMG_STEP=package    create the DMG from the signed app (runs create-dmg)
#   VOICE_DMG_STEP=sign-dmg   sign the DMG
#   VOICE_DMG_STEP=notarize   notarize, staple, validate, Gatekeeper check
# For notarize, VOICE_NOTARY_APPLE_ID / VOICE_NOTARY_TEAM_ID / VOICE_NOTARY_APP_SPECIFIC_PASSWORD
# are used directly when set (CI), so nothing is stored in a keychain; otherwise the
# keychain profile VOICE_NOTARY_PROFILE (default voice-notarize) is used.

set -euo pipefail
STEP="${VOICE_DMG_STEP:-all}"
step() { [[ "${STEP}" == "all" || "${STEP}" == "$1" ]]; }

APP_NAME="Voice"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${SCRIPT_DIR}/Info.plist" 2>/dev/null || true)"
if [[ -z "${VERSION}" ]]; then
    echo "Error: Could not read CFBundleShortVersionString from Info.plist" >&2
    exit 1
fi
DMG_NAME="${APP_NAME}-${VERSION}.dmg"
CERT="${VOICE_CODESIGN_IDENTITY:-Developer ID Application: Leon Johnson (MWW7M2563A)}"
NOTARY_PROFILE="${VOICE_NOTARY_PROFILE:-voice-notarize}"

echo "=== Building ${APP_NAME} ${VERSION} DMG ==="

# --- Determine signing identity ---
# Only the signing steps need the keychain; build, package and notarize-only runs skip
# the lookup (in CI the keychain doesn't exist during those steps).
USE_DEVELOPER_ID=false
if [[ "${STEP}" != "all" && "${STEP}" != "sign-app" && "${STEP}" != "sign-dmg" ]]; then
    :
elif security find-identity -v -p codesigning 2>/dev/null | grep -Fq "${CERT}"; then
    USE_DEVELOPER_ID=true
    echo "Using Developer ID certificate: ${CERT}"
elif [[ -n "${VOICE_CODESIGN_IDENTITY:-}" ]]; then
    echo "Error: Requested signing identity not found: ${CERT}" >&2
    exit 1
elif security find-identity -v -p codesigning 2>/dev/null | grep -q "Voice Dev"; then
    CERT="Voice Dev"
    echo "Developer ID not found. Falling back to Voice Dev certificate."
else
    CERT="-"
    echo "Warning: No Developer ID or Voice Dev certificate found. Using ad-hoc signing." >&2
    echo "  Users will need to right-click > Open on first launch." >&2
fi

# --- Build (universal arm64 + x86_64; no helper binaries or dylibs) ---
if step build; then
    VOICE_UNIVERSAL=1 "${SCRIPT_DIR}/build-app.sh"
fi

# --- Sign ---
if step sign-app; then
echo "Signing..."
if [[ "$CERT" == "-" ]]; then
    codesign --force --sign - --options runtime --entitlements "${SCRIPT_DIR}/Voice.entitlements" "${SCRIPT_DIR}/build.noindex/Voice.app"
    echo "  Ad-hoc signed (not suitable for distribution)"
else
    codesign --force --sign "${CERT}" --timestamp --options runtime \
        --entitlements "${SCRIPT_DIR}/Voice.entitlements" \
        "${SCRIPT_DIR}/build.noindex/Voice.app"
    echo "  Verifying signature..."
    codesign --verify --deep --strict --verbose=2 "${SCRIPT_DIR}/build.noindex/Voice.app"
    echo "  Signed with: ${CERT}"
fi
fi

# --- Create DMG (polished install UX via `create-dmg`) ---
if step package; then
# Requires: brew install create-dmg
echo "Creating DMG..."
hdiutil detach "/Volumes/Voice ${VERSION}" 2>/dev/null || true
rm -f "${SCRIPT_DIR}/${DMG_NAME}"

if ! command -v create-dmg &>/dev/null; then
    echo "Error: create-dmg not found. Install with: brew install create-dmg" >&2
    exit 1
fi

# Background is 1320x800 @2x → window is 660x400 @1x. Arrow centered at y=190.
# Voice.app icon sits left of arrow start; Applications alias sits right of arrow end.
create-dmg \
    --volname "Voice ${VERSION}" \
    --background "${SCRIPT_DIR}/dmg-background.png" \
    --window-pos 200 120 \
    --window-size 660 400 \
    --icon-size 100 \
    --icon "Voice.app" 175 190 \
    --app-drop-link 485 190 \
    --hide-extension "Voice.app" \
    --hdiutil-quiet \
    "${SCRIPT_DIR}/${DMG_NAME}" \
    "${SCRIPT_DIR}/build.noindex/Voice.app"

fi

# --- Sign the DMG ---
if step sign-dmg && [[ "$CERT" != "-" ]]; then
    echo "Signing DMG..."
    codesign --force --sign "${CERT}" --timestamp "${SCRIPT_DIR}/${DMG_NAME}"
fi

# --- Notarization ---
# A notarize-only run happens after CI has deleted the signing keychain, so it can't
# look for the certificate; VOICE_NOTARIZE=1 says a Developer ID release is expected.
if step notarize && [[ "${STEP}" == "notarize" ]] && [[ "${VOICE_NOTARIZE:-0}" == "1" ]]; then
    USE_DEVELOPER_ID=true
fi
if step notarize && [[ "$USE_DEVELOPER_ID" == "true" ]]; then
    NOTARY_AUTH=()
    if [[ -n "${VOICE_NOTARY_APPLE_ID:-}" && -n "${VOICE_NOTARY_TEAM_ID:-}" && -n "${VOICE_NOTARY_APP_SPECIFIC_PASSWORD:-}" ]]; then
        NOTARY_AUTH=(--apple-id "${VOICE_NOTARY_APPLE_ID}" --team-id "${VOICE_NOTARY_TEAM_ID}" --password "${VOICE_NOTARY_APP_SPECIFIC_PASSWORD}")
    elif xcrun notarytool history --keychain-profile "${NOTARY_PROFILE}" &>/dev/null; then
        NOTARY_AUTH=(--keychain-profile "${NOTARY_PROFILE}")
    fi
    if [[ "${#NOTARY_AUTH[@]}" -gt 0 ]]; then
        echo "Notarizing DMG (this may take a few minutes)..."
        xcrun notarytool submit "${SCRIPT_DIR}/${DMG_NAME}" "${NOTARY_AUTH[@]}" --wait
        echo "Stapling notarization ticket..."
        xcrun stapler staple "${SCRIPT_DIR}/${DMG_NAME}"
        echo "Notarization complete."
    else
        echo "Error: Notarization credentials are required for a Developer ID release." >&2
        echo "Configure them with:" >&2
        echo "  xcrun notarytool store-credentials ${NOTARY_PROFILE} \\"
        echo "    --apple-id YOUR_APPLE_ID \\"
        echo "    --team-id MWW7M2563A \\"
        echo "    --password APP_SPECIFIC_PASSWORD"
        exit 1
    fi

    echo "Validating stapled notarization ticket..."
    xcrun stapler validate "${SCRIPT_DIR}/${DMG_NAME}"
    echo "Verifying DMG with Gatekeeper..."
    spctl --assess --type open --context context:primary-signature -vvvv "${SCRIPT_DIR}/${DMG_NAME}"
fi

if [[ -f "${SCRIPT_DIR}/${DMG_NAME}" ]]; then
    echo ""
    echo "=== ${STEP}: ${DMG_NAME} ==="
    echo "  Size: $(du -h "${SCRIPT_DIR}/${DMG_NAME}" | cut -f1)"
    echo ""
fi
