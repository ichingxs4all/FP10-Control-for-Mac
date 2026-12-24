#!/bin/sh
# Builds "FP10 Control for Mac.app" next to this script (macOS 12 or later, Intel and Apple silicon).
set -e
cd "$(dirname "$0")"
A="FP10 Control for Mac.app/Contents"
mkdir -p "$A/MacOS"
cat > "$A/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>FP10 Control for Mac</string>
<key>CFBundleIdentifier</key><string>local.fp10control</string>
<key>CFBundleExecutable</key><string>FP10Control</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>12.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSMicrophoneUsageDescription</key><string>Shows the FP10 input levels. Audio is not recorded or saved.</string>
</dict></plist>
P
clang -fobjc-arc -Wall -O2 -arch x86_64 -arch arm64 -mmacosx-version-min=12.0 main.m \
  -framework Cocoa -framework CoreAudio -framework AVFoundation -framework IOKit -o "$A/MacOS/FP10Control"
codesign --force -s - "FP10 Control for Mac.app"
