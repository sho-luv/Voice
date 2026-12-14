#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# build-app.sh — Compile Voice and assemble an unsigned build.noindex/Voice.app.
#
# Usage:
#   ./build-app.sh
#   VOICE_BUNDLE_MODELS=1 ./build-app.sh    # also copy installed models into the bundle
#   VOICE_UNIVERSAL=1 ./build-app.sh        # universal arm64 + x86_64 (Intel) app
#
# Shared by install.sh (local install) and create-dmg.sh (release). Signing is
# left to the caller. The speech/cleanup engine is linked statically, so the
# bundle is just the executable, Info.plist and icon — no helper binaries,
# no dylibs. Models are downloaded (and SHA-256 verified) by the app on first
# launch unless VOICE_BUNDLE_MODELS=1.
#
# The output goes to build.noindex/ so Spotlight lists only the installed copy
# in /Applications. The bundle's Info.plist (never the tracked Info.plist) is
# stamped with VoiceGitCommit ("-dirty" when tracked files had uncommitted
# changes), VoiceGitBranch and VoiceBuildDate; install.sh's regression guard and
# the menu bar menu read them. Stamping happens here, before the caller signs.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="${SCRIPT_DIR}/build.noindex"
APP_BUNDLE="${BUILD_DIR}/Voice.app"
APP_DIR="${APP_BUNDLE}/Contents"
BINARY="${BUILD_DIR}/Voice"
MODEL_DIR="${HOME}/Library/Application Support/Voice/Models"
MACOS_MIN="14.0"

"${SCRIPT_DIR}/engine/build.sh"

if [[ "${VOICE_UNIVERSAL:-0}" == "1" ]]; then
    ARCHS=(arm64 x86_64)
else
    ARCHS=("$(uname -m)")
fi

# Every Swift source: the app core, the engine wrapper, the design system,
# the SwiftUI screens and the supporter store.
SWIFT_SOURCES=(
    "${SCRIPT_DIR}/Voice.swift"
    "${SCRIPT_DIR}/SpeechEngine.swift"
    "${SCRIPT_DIR}/AudioCapture.swift"
    "${SCRIPT_DIR}/AudioPrep.swift"
    "${SCRIPT_DIR}/Notetaker.swift"
    "${SCRIPT_DIR}/ModelDownload.swift"
    "${SCRIPT_DIR}"/Design/*.swift
    "${SCRIPT_DIR}"/Views/*.swift
    "${SCRIPT_DIR}"/Support/*.swift
)

# swiftc builds one arch per invocation; for a universal app compile each and
# lipo the executables. The linker picks the matching slice from the fat engine.
compile_arch() { # arch outfile
    swiftc -O -parse-as-library -target "$1-apple-macos${MACOS_MIN}" -o "$2" \
        "${SWIFT_SOURCES[@]}" \
        "${SCRIPT_DIR}/VoiceExceptionCatcher.m" \
        -import-objc-header "${SCRIPT_DIR}/Voice-Bridging-Header.h" \
        -I"${SCRIPT_DIR}/engine" \
        -L"${SCRIPT_DIR}/engine/build" -lvoiceengine -lc++ \
        -framework Cocoa -framework ApplicationServices \
        -framework UserNotifications -framework AVFoundation \
        -framework CoreAudio -framework Metal -framework Accelerate \
        -framework SwiftUI -framework SceneKit -framework QuartzCore \
        -Xlinker -x \
        -Xlinker -dead_strip
}

mkdir -p "${BUILD_DIR}"
echo "Compiling Voice (${ARCHS[*]})..."
if [[ "${#ARCHS[@]}" -eq 1 ]]; then
    compile_arch "${ARCHS[0]}" "${BINARY}"
else
    slices=()
    for arch in "${ARCHS[@]}"; do
        compile_arch "${arch}" "${BINARY}-${arch}"
        slices+=("${BINARY}-${arch}")
    done
    lipo -create -output "${BINARY}" "${slices[@]}"
    rm -f "${slices[@]}"
fi

echo "Creating app bundle..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_DIR}/MacOS" "${APP_DIR}/Resources"
cp "${BINARY}" "${APP_DIR}/MacOS/Voice"
cp "${SCRIPT_DIR}/Info.plist" "${APP_DIR}/Info.plist"

# Stamp where this build came from (see the header). Before signing, which the caller does.
PLIST="${APP_DIR}/Info.plist"
GIT_COMMIT="$(git -C "${SCRIPT_DIR}" rev-parse --short HEAD)"
git -C "${SCRIPT_DIR}" diff --quiet HEAD -- || GIT_COMMIT="${GIT_COMMIT}-dirty"
GIT_BRANCH="$(git -C "${SCRIPT_DIR}" rev-parse --abbrev-ref HEAD)"
BUILD_DATE="$(date '+%Y-%m-%d %H:%M:%S %z')"
/usr/libexec/PlistBuddy -c "Add :VoiceGitCommit string ${GIT_COMMIT}" "${PLIST}"
/usr/libexec/PlistBuddy -c "Add :VoiceGitBranch string ${GIT_BRANCH}" "${PLIST}"
/usr/libexec/PlistBuddy -c "Add :VoiceBuildDate string ${BUILD_DATE}" "${PLIST}"
echo "Stamped build ${GIT_COMMIT} · ${GIT_BRANCH} · ${BUILD_DATE}"
cp "${SCRIPT_DIR}/Voice.icns" "${APP_DIR}/Resources/Voice.icns"
# Designed mic renders (MicModel.renderImage); styles without one are built from primitives.
cp -R "${SCRIPT_DIR}/Resources/Mics" "${APP_DIR}/Resources/Mics"
# Voice activity model (Silero v6.2.0, MIT), from
# https://huggingface.co/ggml-org/whisper-vad at 9ffd54a1e1ee413ddf265af9913beaf518d1639b.
VAD_MODEL="${SCRIPT_DIR}/Resources/Models/ggml-silero-v6.2.0.bin"
VAD_SHA256="2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987"
if [[ "$(shasum -a 256 "${VAD_MODEL}" | cut -d' ' -f1)" != "${VAD_SHA256}" ]]; then
    echo "Error: ${VAD_MODEL} is missing or does not match its checksum" >&2
    exit 1
fi
mkdir -p "${APP_DIR}/Resources/Models"
cp "${VAD_MODEL}" "${APP_DIR}/Resources/Models/"

if [[ "${VOICE_BUNDLE_MODELS:-0}" == "1" ]]; then
    # File names must match ModelCatalog in SpeechEngine.swift.
    for model in ggml-parakeet-tdt-0.6b-v3-q4_0.bin qwen2.5-1.5b-instruct-q4_0.gguf; do
        if [[ ! -f "${MODEL_DIR}/${model}" ]]; then
            echo "Error: VOICE_BUNDLE_MODELS=1 but ${model} is not in ${MODEL_DIR}" >&2
            echo "  Launch Voice once to download it." >&2
            exit 1
        fi
        echo "  Bundling ${model} ($(du -h "${MODEL_DIR}/${model}" | cut -f1))"
        cp "${MODEL_DIR}/${model}" "${APP_DIR}/Resources/"
    done
fi

echo "Built ${APP_BUNDLE} ($(du -sh "${APP_BUNDLE}" | cut -f1))"
