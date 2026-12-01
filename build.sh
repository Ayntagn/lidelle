#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"

APP="Lidelle"
BUNDLE="${APP}.app"

echo "▸ Building ${APP} and lite (release)…"
swift build -c release "$@" 2>&1
BUILD="$(swift build -c release --show-bin-path "$@")"

echo "▸ Packaging ${BUNDLE}…"
rm -rf "${BUNDLE}"
mkdir -p "${BUNDLE}/Contents/MacOS"
mkdir -p "${BUNDLE}/Contents/Resources" "${BUNDLE}/Contents/Helpers" "${BUNDLE}/Contents/Frameworks"

cp "${BUILD}/LiteEdit" "${BUNDLE}/Contents/MacOS/${APP}"
cp "${BUILD}/lite" "${BUNDLE}/Contents/Helpers/lite"
chmod +x "${BUNDLE}/Contents/Helpers/lite"
cp -R "${BUILD}/LiteEdit_LiteEditSyntax.bundle" "${BUNDLE}/Contents/Resources/"

for language in Swift TypeScript TSX; do
  library="${BUNDLE}/Contents/Frameworks/libLiteEditGrammar${language}.dylib"
  cp "${BUILD}/libLiteEditGrammar${language}.dylib" "$library"
  xcrun strip -S -x "$library"
  codesign --force --sign - "$library"
done

for language in en zh-Hans; do
  cp -R "Sources/LiteEditPluginAPI/Resources/${language}.lproj" "${BUNDLE}/Contents/Resources/"
  plutil -convert binary1 "${BUNDLE}/Contents/Resources/${language}.lproj/Localizable.strings"
done

mkdir -p "${BUNDLE}/Contents/Resources/Licenses"
for project in tree-sitter tree-sitter-{go,swift,rust,typescript,javascript,python}; do
  cp "Vendor/${project}/LICENSE" "${BUNDLE}/Contents/Resources/Licenses/${project}.txt"
done
cp "Vendor/TreeSitterLanguages.LICENSE" "${BUNDLE}/Contents/Resources/Licenses/TreeSitterLanguages.txt"

if [ -f "LiteEdit.icns" ]; then
  cp "LiteEdit.icns" "${BUNDLE}/Contents/Resources/AppIcon.icns"
fi

cat > "${BUNDLE}/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>Lidelle</string>
  <key>CFBundleDisplayName</key>
  <string>Lidelle</string>
  <key>CFBundleIdentifier</key>
  <string>com.lidelle.app</string>
  <key>CFBundleVersion</key>
  <string>1.0.0</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0.0</string>
  <key>CFBundleExecutable</key>
  <string>Lidelle</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>NSSupportsAutomaticGraphicsSwitching</key>
  <true/>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleLocalizations</key>
  <array><string>en</string><string>zh-Hans</string></array>
  <key>UTExportedTypeDeclarations</key>
  <array>
    <dict>
      <key>UTTypeIdentifier</key>
      <string>com.lidelle.app.handoff</string>
      <key>UTTypeDescription</key>
      <string>Lidelle CLI handoff</string>
      <key>UTTypeConformsTo</key>
      <array><string>public.data</string></array>
      <key>UTTypeTagSpecification</key>
      <dict>
        <key>public.filename-extension</key>
        <array><string>litehandoff</string></array>
      </dict>
    </dict>
  </array>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key>
      <string>All Files</string>
      <key>CFBundleTypeRole</key>
      <string>Editor</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.text</string>
        <string>public.plain-text</string>
        <string>public.source-code</string>
      </array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key>
      <string>Image, SVG or PDF</string>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSHandlerRank</key>
      <string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.image</string>
        <string>public.svg-image</string>
        <string>com.adobe.pdf</string>
      </array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key>
      <string>Lidelle CLI handoff</string>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSItemContentTypes</key>
      <array><string>com.lidelle.app.handoff</string><string>com.liteedit.app.handoff</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST
plutil -convert binary1 "${BUNDLE}/Contents/Info.plist"

# Keep debug and local symbols in the SwiftPM products for development.
# Strip the packaged copies before applying their final signatures.
xcrun strip -S -x "${BUNDLE}/Contents/MacOS/${APP}"
xcrun strip -S -x "${BUNDLE}/Contents/Helpers/lite"
codesign --force --sign - "${BUNDLE}/Contents/Helpers/lite"
codesign --force --sign - "${BUNDLE}"

echo ""
echo "✓ Built ${BUNDLE} ($(du -sh "${BUNDLE}" | cut -f1) on disk)"
echo "  Run:  open ${BUNDLE}"
echo "  Copy: cp -r ${BUNDLE} /Applications/"
