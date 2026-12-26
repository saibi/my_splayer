#!/bin/bash
# build/my_splayer.app을 만든다. 실행: ./build.sh && open build/my_splayer.app
set -eu
cd "$(dirname "$0")"
app=build/my_splayer.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/engine"
swiftc -O -swift-version 5 -module-name main -target arm64-apple-macosx14.0 app/main.swift -o "$app/Contents/MacOS/my_splayer"
cp engine/*.py "$app/Contents/Resources/engine/"
cp app/icon.icns "$app/Contents/Resources/"  # app/icon.swift로 만든 그림
cp LICENSE THIRD_PARTY_NOTICES.txt "$app/Contents/Resources/"  # 정보 창에 나온다
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>io.github.saibi.my-splayer</string>
  <key>CFBundleName</key><string>my_splayer</string>
  <key>CFBundleExecutable</key><string>my_splayer</string>
  <key>CFBundleIconFile</key><string>icon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$(cat VERSION)</string>
  <key>CFBundleVersion</key><string>$(cat VERSION)</string>
  <key>NSHumanReadableCopyright</key><string>Copyright (c) 2026 Youngmin Kim. MIT License</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict>
</plist>
EOF
codesign --force --sign - "$app"
echo "$app $(cat VERSION)"
