#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Deletes a keychain made by import-signing-keychain.sh and restores the login keychain
# as the default, so nothing that runs afterwards can use the signing identity.
set -euo pipefail
KEYCHAIN_PATH="${1:-}"
if [[ -n "${KEYCHAIN_PATH}" && -f "${KEYCHAIN_PATH}" ]]; then
    security delete-keychain "${KEYCHAIN_PATH}"
fi
LOGIN="${HOME}/Library/Keychains/login.keychain-db"
if [[ -f "${LOGIN}" ]]; then
    security default-keychain -s "${LOGIN}" || true
    security list-keychain -d user -s "${LOGIN}" || true
fi
if security find-identity -v -p codesigning 2>/dev/null | grep -q "Developer ID Application"; then
    echo "::error::A Developer ID identity is still available after deleting the keychain"
    exit 1
fi
echo "Signing keychain deleted."
