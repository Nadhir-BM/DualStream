#!/bin/bash
set -e

# ==============================================================================
# Script de création du DMG et du ZIP Release DualStream pour macOS
# ==============================================================================

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$PROJECT_DIR/build"
ICON_ICNS="$PROJECT_DIR/App/Resources/AppIcon.icns"
TEMP_DMG_SOURCE="/tmp/dualstream_dmg_source"
BG_IMAGE="/tmp/dualstream_bg_opaque.png"

cd "$PROJECT_DIR"

APP_VER="${1:-$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PROJECT_DIR/App/Info.plist" 2>/dev/null || echo "1.0.0")}"
APP_VER="${APP_VER#v}"
OUTPUT_DMG="$DIST_DIR/DualStream-v${APP_VER}.dmg"
OUTPUT_ZIP="$DIST_DIR/DualStream-v${APP_VER}.zip"

# version.json : réponse de secours de l'app quand l'API GitHub ne répond pas. Doit annoncer le build publié.
BUILD_NUM="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$PROJECT_DIR/App/Info.plist")"
/usr/bin/sed -i '' -E "s/\"name\": \"DualStream v[^\"]*\"/\"name\": \"DualStream v${APP_VER} - Build ${BUILD_NUM}\"/; s/\"tag_name\": \"[^\"]*\"/\"tag_name\": \"v${APP_VER}\"/; s/\"body\": \"[^\"]*\"/\"body\": \"See the release page for what is new in Build ${BUILD_NUM}.\"/; s/DualStream-v[0-9.]+\.(dmg|zip)/DualStream-v${APP_VER}.\1/g" "$PROJECT_DIR/version.json"

echo "1. Icônes : AppIcon.icns et AppIcon-<Couleur>.png sont déjà dans App/Resources"
echo "   (pour les refaire depuis Scripts/icon-sources : swift Scripts/make_app_icons.swift)"

echo "2. Génération du fond Liquid Glass Retina (640x440 @2x)..."
swiftc -module-cache-path /tmp/clang-module-cache "$PROJECT_DIR/Scripts/generate_dmg_background.swift" -o /tmp/gen_dualstream_dmg_bg
/tmp/gen_dualstream_dmg_bg

echo "3. Compilation de DualStream.app en mode Release..."
xcodebuild -project "$PROJECT_DIR/DualStream.xcodeproj" \
           -scheme DualStream \
           -configuration Release \
           -derivedDataPath /tmp/DualStream_DerivedData \
           CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache \
           SWIFT_MODULECACHE_PATH=/tmp/swift-module-cache \
           OTHER_SWIFT_FLAGS="-disable-sandbox" \
           CODE_SIGN_IDENTITY="-" \
           build -quiet

BUILT_APP="/tmp/DualStream_DerivedData/Build/Products/Release/DualStream.app"

# Symboles de débogage : l'app publiée en est dépourvue (plus légère). Les garder pour lire un plantage de ce build.
BUILT_DSYM="$BUILT_APP.dSYM"
if [ -d "$BUILT_DSYM" ]; then
    mkdir -p "$DIST_DIR"
    rm -f "$DIST_DIR/DualStream-v${APP_VER}-build${BUILD_NUM}.dSYM.zip"
    ditto -c -k --keepParent "$BUILT_DSYM" "$DIST_DIR/DualStream-v${APP_VER}-build${BUILD_NUM}.dSYM.zip"
fi

echo "3. Préparation du dossier source DMG..."
rm -rf "$TEMP_DMG_SOURCE" && mkdir -p "$TEMP_DMG_SOURCE"
ditto "$BUILT_APP" "$TEMP_DMG_SOURCE/DualStream.app"
# macOS garde en mémoire la liste des widgets tant que leur version ne change pas : une version propre à chaque build,
# sinon les widgets ajoutés par une mise à jour n'apparaissent pas (les builds repartent à 1 à chaque version).
WIDGET_PLIST="$TEMP_DMG_SOURCE/DualStream.app/Contents/PlugIns/DualStreamWidget.appex/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${APP_VER}" -c "Set :CFBundleVersion ${APP_VER}.${BUILD_NUM}" "$WIDGET_PLIST"
# Le widget d'abord, avec ses propres droits : avec --deep, il recevrait ceux de l'app et macOS le refuserait.
codesign --force --sign - --entitlements "$PROJECT_DIR/Widget/DualStreamWidget.entitlements" --identifier "com.nadhir.dualstream.widget" "$TEMP_DMG_SOURCE/DualStream.app/Contents/PlugIns/DualStreamWidget.appex"
codesign --force --sign - --entitlements "$PROJECT_DIR/App/DualStream.entitlements" --identifier "com.nadhir.dualstream" "$TEMP_DMG_SOURCE/DualStream.app"

mkdir -p "$DIST_DIR"
rm -rf "$DIST_DIR/DualStream.app"
ditto "$TEMP_DMG_SOURCE/DualStream.app" "$DIST_DIR/DualStream.app"

echo "4. Démontage des anciens volumes éventuels..."
hdiutil detach "/Volumes/DualStream" -force 2>/dev/null || true
hdiutil detach "/Volumes/DualStream 1" -force 2>/dev/null || true

echo "5. Création des archives DMG et ZIP v${APP_VER}..."
rm -f "$OUTPUT_DMG" "$OUTPUT_ZIP"

if command -v create-dmg >/dev/null 2>&1; then
    VOLICON_ARGS=()
    if [ -f "$ICON_ICNS" ]; then
        VOLICON_ARGS=(--volicon "$ICON_ICNS")
    fi

    create-dmg \
      --volname "DualStream" \
      "${VOLICON_ARGS[@]}" \
      --background "$BG_IMAGE" \
      --window-pos 200 120 \
      --window-size 640 440 \
      --icon-size 96 \
      --text-size 13 \
      --icon "DualStream.app" 175 195 \
      --hide-extension "DualStream.app" \
      --app-drop-link 465 195 \
      --overwrite \
      "$OUTPUT_DMG" \
      "$TEMP_DMG_SOURCE" || hdiutil create -volname "DualStream" -srcfolder "$TEMP_DMG_SOURCE" -ov -format UDZO "$OUTPUT_DMG" -quiet
else
    ln -sf /Applications "$TEMP_DMG_SOURCE/Applications"
    mkdir -p "$TEMP_DMG_SOURCE/.background"
    cp "$BG_IMAGE" "$TEMP_DMG_SOURCE/.background/background.png"
    if [ -f "$ICON_ICNS" ]; then
        cp "$ICON_ICNS" "$TEMP_DMG_SOURCE/.VolumeIcon.icns"
    fi

    RW_DMG="/tmp/dualstream_rw.dmg"
    rm -f "$RW_DMG"
    if hdiutil create -volname "DualStream" -srcfolder "$TEMP_DMG_SOURCE" -ov -format UDRW "$RW_DMG" -quiet 2>/dev/null && \
       hdiutil attach "$RW_DMG" -mountpoint "/Volumes/DualStream" -nobrowse -quiet 2>/dev/null; then
        osascript <<APPLESCRIPT 2>/dev/null || true
        tell application "Finder"
            tell disk "DualStream"
                open
                set current view of container window to icon view
                set toolbar visible of container window to false
                set statusbar visible of container window to false
                set the bounds of container window to {200, 120, 840, 560}
                set viewOptions to the icon view options of container window
                set arrangement of viewOptions to not arranged
                set icon size of viewOptions to 96
                set text size of viewOptions to 13
                set background picture of viewOptions to file ".background:background.png"
                set position of item "DualStream.app" of container window to {175, 195}
                set position of item "Applications" of container window to {465, 195}
                close
                open
                update without registering applications
                delay 1
            end tell
        end tell
APPLESCRIPT
        sync
        hdiutil detach "/Volumes/DualStream" -force -quiet 2>/dev/null || true
        hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -o "$OUTPUT_DMG" -quiet
        rm -f "$RW_DMG"
    else
        hdiutil create -volname "DualStream" -srcfolder "$TEMP_DMG_SOURCE" -ov -format UDZO "$OUTPUT_DMG" -quiet
    fi
fi

ditto -c -k --sequesterRsrc --keepParent "$TEMP_DMG_SOURCE/DualStream.app" "$OUTPUT_ZIP"

echo "6. Application de l'icône sur le DMG..."
swift -module-cache-path /tmp/clang-module-cache - << EOF || true
import AppKit

if let img = NSImage(contentsOfFile: "$ICON_ICNS") {
    _ = NSWorkspace.shared.setIcon(img, forFile: "$OUTPUT_DMG", options: [])
}
EOF

echo "DMG prêt : $OUTPUT_DMG"
echo "ZIP prêt : $OUTPUT_ZIP"
