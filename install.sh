#!/bin/bash

set -euo pipefail

# SilentAirDrop Terminal Installer

APP_NAME="SilentAirDrop"
APP_DEST="/Applications/${APP_NAME}.app"
DMG_URL="https://github.com/gaptriko/SilentAirDrop/releases/latest/download/SilentAirDrop.dmg"

TEMP_DIR="$(mktemp -d)"
MOUNT_POINT="$(mktemp -d)"
MOUNTED=0
STAGE_DIR=""
BACKUP_APP=""

cleanup() {
    if [[ "$MOUNTED" -eq 1 ]]; then
        hdiutil detach "$MOUNT_POINT" -quiet >/dev/null 2>&1 || hdiutil detach "$MOUNT_POINT" -force -quiet >/dev/null 2>&1 || true
    fi
    if [[ -n "$BACKUP_APP" && -e "$BACKUP_APP" && ! -e "$APP_DEST" ]]; then
        mv "$BACKUP_APP" "$APP_DEST" >/dev/null 2>&1 || true
    fi
    if [[ -n "$STAGE_DIR" && -d "$STAGE_DIR" ]]; then
        rm -rf "$STAGE_DIR"
    fi
    rmdir "$MOUNT_POINT" >/dev/null 2>&1 || true
    rm -rf "$TEMP_DIR"
}
trap cleanup EXIT

echo "🚀 Downloading ${APP_NAME}..."
DMG_PATH="${TEMP_DIR}/${APP_NAME}.dmg"
curl -fsSL -o "$DMG_PATH" "$DMG_URL"

if [[ ! -s "$DMG_PATH" ]]; then
    echo "❌ Download failed. Make sure the release exists on GitHub." >&2
    exit 1
fi

echo "💽 Mounting DMG..."
hdiutil attach "$DMG_PATH" -nobrowse -readonly -mountpoint "$MOUNT_POINT" >/dev/null
MOUNTED=1

SOURCE_APP="${MOUNT_POINT}/${APP_NAME}.app"
if [[ ! -d "$SOURCE_APP" ]]; then
    echo "❌ Expected ${APP_NAME}.app not found in downloaded DMG." >&2
    exit 1
fi

if ! codesign --verify --strict "$SOURCE_APP"; then
    echo "❌ Code signature verification failed for ${APP_NAME}.app." >&2
    exit 1
fi

echo "📂 Staging ${APP_NAME}.app..."
STAGE_DIR="$(mktemp -d "/Applications/.${APP_NAME}.staging.XXXXXX")"
STAGING_APP="${STAGE_DIR}/${APP_NAME}.app"
ditto "$SOURCE_APP" "$STAGING_APP"

if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
    echo "⏹ Quitting running ${APP_NAME}..."
    osascript -e "tell application \"${APP_NAME}\" to quit" >/dev/null 2>&1 || true
    for _ in {1..20}; do
        if ! pgrep -x "$APP_NAME" >/dev/null 2>&1; then
            break
        fi
        sleep 0.25
    done
fi

echo "📂 Installing to /Applications..."
if [[ -e "$APP_DEST" ]]; then
    BACKUP_APP="${STAGE_DIR}/${APP_NAME}.backup.app"
    mv "$APP_DEST" "$BACKUP_APP"
fi
mv "$STAGING_APP" "$APP_DEST"

if [[ -n "$BACKUP_APP" && -e "$BACKUP_APP" ]]; then
    rm -rf "$BACKUP_APP"
    BACKUP_APP=""
fi

echo "🧹 Removing quarantine flag (Gatekeeper)..."
xattr -dr com.apple.quarantine "$APP_DEST" 2>/dev/null || true

echo "✨ Opening ${APP_NAME}..."
open "$APP_DEST"

echo "✅ Installation complete!"
