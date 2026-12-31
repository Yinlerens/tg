#!/usr/bin/env bash
set -euo pipefail

# One-command installer for macOS / Codemagic CI:
# Clones (if missing) official Telegram-iOS at pinned commit, copies submodules/TurboVideoEngine,
# and applies the verified surgical patch.
#
# Usage:
#   ./apply-to-telegram-ios.sh /path/to/Telegram-iOS

TARGET_DIR="${1:-./Telegram-iOS}"
UPSTREAM_REF="${TG_UPSTREAM_REF:-4334a025cfdfcbf10ed5d98d5f07914797e7c19f}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [ ! -d "${TARGET_DIR}/.git" ]; then
    echo "[1/3] Cloning official Telegram-iOS @ ${UPSTREAM_REF} into ${TARGET_DIR}..."
    mkdir -p "${TARGET_DIR}"
    git -C "${TARGET_DIR}" init
    git -C "${TARGET_DIR}" remote add origin https://github.com/TelegramMessenger/Telegram-iOS.git
    git -C "${TARGET_DIR}" fetch --depth 1 origin "${UPSTREAM_REF}"
    git -C "${TARGET_DIR}" checkout FETCH_HEAD
    git -C "${TARGET_DIR}" submodule update --init --recursive --depth 1 --jobs 8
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
