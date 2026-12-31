#!/usr/bin/env bash
set -euo pipefail

# One-command installer for macOS build machine:
# Clones or updates Telegram-iOS, copies submodules/TurboVideoEngine, and applies the surgical patch.
#
# Usage:
#   ./apply-to-telegram-ios.sh /path/to/Telegram-iOS

TARGET_DIR="${1:-./Telegram-iOS}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [ ! -d "${TARGET_DIR}/.git" ]; then
    echo "[1/3] Cloning official Telegram-iOS main branch into ${TARGET_DIR}..."
    git clone --recursive --depth 1 https://github.com/TelegramMessenger/Telegram-iOS.git "${TARGET_DIR}"
else
    echo "[1/3] Using existing Telegram-iOS repo at ${TARGET_DIR}"
fi

echo "[2/3] Copying submodules/TurboVideoEngine..."
rm -rf "${TARGET_DIR}/submodules/TurboVideoEngine"
cp -R "${ROOT_DIR}/ios-module/submodules/TurboVideoEngine" "${TARGET_DIR}/submodules/TurboVideoEngine"

echo "[3/3] Applying verified surgical integration patch..."
git -C "${TARGET_DIR}" apply --check "${ROOT_DIR}/ios-patches/telegram-ios-turbo.patch"
git -C "${TARGET_DIR}" apply "${ROOT_DIR}/ios-patches/telegram-ios-turbo.patch"

echo ""
echo "[OK] TurboVideoEngine integrated cleanly into ${TARGET_DIR}!"
echo "Next on macOS (with Xcode + Bazel installed):"
echo "  cd \"${TARGET_DIR}\""
echo "  python3 build-system/Make/Make.py \\"
echo "    --cacheDir=\"\$HOME/telegram-bazel-cache\" \\"
echo "    generateProject \\"
echo "    --configurationPath=\"build-system/template_minimal_development_configuration.json\" \\"
echo "    --xcodeManagedCodesigning"
