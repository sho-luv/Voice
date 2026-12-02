#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Creates a temporary keychain holding the Developer ID certificate and makes it the
# default, for the release workflow's codesign steps only. Writes `path=<keychain>` to
# $GITHUB_OUTPUT; delete-signing-keychain.sh removes it right after signing.
# Needs VOICE_BUILD_CERTIFICATE_P12_BASE64 and VOICE_BUILD_CERTIFICATE_PASSWORD.
set -euo pipefail

KEYCHAIN_PATH="${RUNNER_TEMP}/voice-build-$(openssl rand -hex 4).keychain-db"
KEYCHAIN_PASSWORD="$(openssl rand -hex 16)"
CERT_PATH="${RUNNER_TEMP}/voice-cert.p12"
CERT_B64_PATH="${RUNNER_TEMP}/voice-cert.p12.b64"
trap 'rm -f "${CERT_PATH}" "${CERT_B64_PATH}"' EXIT

umask 077
printf '%s' "${VOICE_BUILD_CERTIFICATE_P12_BASE64}" > "${CERT_B64_PATH}"
base64 -D -i "${CERT_B64_PATH}" -o "${CERT_PATH}"

security create-keychain -p "${KEYCHAIN_PASSWORD}" "${KEYCHAIN_PATH}"
security set-keychain-settings -lut 900 "${KEYCHAIN_PATH}"
security unlock-keychain -p "${KEYCHAIN_PASSWORD}" "${KEYCHAIN_PATH}"
security import "${CERT_PATH}" -k "${KEYCHAIN_PATH}" -P "${VOICE_BUILD_CERTIFICATE_PASSWORD}" -T /usr/bin/codesign -T /usr/bin/security
security set-key-partition-list -S apple-tool:,apple: -s -k "${KEYCHAIN_PASSWORD}" "${KEYCHAIN_PATH}" >/dev/null
security list-keychain -d user -s "${KEYCHAIN_PATH}" $(security list-keychains -d user | tr -d '"')
security default-keychain -s "${KEYCHAIN_PATH}"

echo "path=${KEYCHAIN_PATH}" >> "$GITHUB_OUTPUT"
