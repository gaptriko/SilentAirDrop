#!/bin/bash

set -euo pipefail

# SilentAirDrop Build Script

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="SilentAirDrop"
APP_BUNDLE="${SCRIPT_DIR}/${APP_NAME}.app"
DMG_NAME="${SCRIPT_DIR}/${APP_NAME}.dmg"
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
SWIFT_SOURCES=("${SCRIPT_DIR}/main.swift" "${SCRIPT_DIR}/FileBehaviorRules.swift" "${SCRIPT_DIR}/FileRulesWindowController.swift")
TEST_SOURCES=("${SCRIPT_DIR}/FileBehaviorRules.swift" "${SCRIPT_DIR}/Tests/main.swift")
SILENT_AIRDROP_MODULE_CACHE="${TMPDIR:-/tmp}/SilentAirDropModuleCache"

BUILD_DIR="$(mktemp -d)"
cleanup() {
    rm -rf "$BUILD_DIR"
}
trap cleanup EXIT

STAGED_APP="${BUILD_DIR}/${APP_NAME}.app"
STAGED_DMG="${BUILD_DIR}/${APP_NAME}.dmg"
DMG_TEMP="${BUILD_DIR}/DMG_TEMP"

mkdir -p "$SILENT_AIRDROP_MODULE_CACHE"

# 1. Compile and run unit checks before packaging
echo "🧪 Running file-rule tests..."
swiftc "${TEST_SOURCES[@]}" -o "${BUILD_DIR}/${APP_NAME}_tests" \
    -module-cache-path "$SILENT_AIRDROP_MODULE_CACHE" \
    -framework Foundation -framework UniformTypeIdentifiers
"${BUILD_DIR}/${APP_NAME}_tests"

echo "📦 Building $APP_NAME..."

# 2. Create staged bundle structure
mkdir -p "${STAGED_APP}/Contents/MacOS"
mkdir -p "${STAGED_APP}/Contents/Resources"

# 3. Copy Plist & Icon
cp "${SCRIPT_DIR}/Info.plist" "${STAGED_APP}/Contents/"
cp "${SCRIPT_DIR}/AppIcon.icns" "${STAGED_APP}/Contents/Resources/"

# 4. Compile Universal Binary
echo "🔨 Compiling Swift code..."

echo "  ▸ Compiling arm64..."
swiftc "${SWIFT_SOURCES[@]}" -o "${BUILD_DIR}/${APP_NAME}_arm64" \
    -target arm64-apple-macos13.0 \
    -module-cache-path "$SILENT_AIRDROP_MODULE_CACHE" \
    -O -framework AppKit -framework Foundation -framework CoreGraphics -framework ServiceManagement -framework UniformTypeIdentifiers

echo "  ▸ Compiling x86_64..."
swiftc "${SWIFT_SOURCES[@]}" -o "${BUILD_DIR}/${APP_NAME}_x86" \
    -target x86_64-apple-macos13.0 \
    -module-cache-path "$SILENT_AIRDROP_MODULE_CACHE" \
    -O -framework AppKit -framework Foundation -framework CoreGraphics -framework ServiceManagement -framework UniformTypeIdentifiers

echo "  ▸ Creating Universal Binary with lipo..."
lipo -create "${BUILD_DIR}/${APP_NAME}_arm64" "${BUILD_DIR}/${APP_NAME}_x86" -output "${STAGED_APP}/Contents/MacOS/${APP_NAME}"

# 5. Clean extended attributes (Required for codesign)
echo "🧹 Cleaning extended attributes..."
xattr -cr "$STAGED_APP"

# 6. Sign the App (defaults to ad-hoc '-' when CODESIGN_IDENTITY is unset)
if [[ "$CODESIGN_IDENTITY" == "-" ]]; then
    echo "🔐 Ad-hoc signing the app..."
else
    echo "🔐 Signing the app with identity: ${CODESIGN_IDENTITY}..."
fi
codesign --force --sign "$CODESIGN_IDENTITY" "$STAGED_APP"

echo "🔍 Verifying code signature..."
codesign --verify --strict "$STAGED_APP"

# 7. Refresh icon timestamp
touch "$STAGED_APP"

# 8. Create DMG in temp staging dir
echo "🗜 Preparing DMG folder..."
mkdir -p "$DMG_TEMP"
ditto "$STAGED_APP" "${DMG_TEMP}/${APP_NAME}.app"
ln -s /Applications "${DMG_TEMP}/Applications"

echo "🗜 Creating DMG image..."
hdiutil create -volname "$APP_NAME" -srcfolder "$DMG_TEMP" -ov -format UDZO "$STAGED_DMG" > /dev/null

# 9. Replace outputs only after all checks succeed
rm -rf "$APP_BUNDLE"
mv "$STAGED_APP" "$APP_BUNDLE"
mv -f "$STAGED_DMG" "$DMG_NAME"

echo "✅ Success! Built ${APP_BUNDLE} and ${DMG_NAME}"
