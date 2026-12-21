#!/bin/zsh
# Offscreen render pass. Output goes to .build/review, never into the user's clipboard.
set -euo pipefail
setopt extendedglob
cd "${0:A:h:h}"
app=.build/krnl/Review.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string "studio.krnl.clipbubble.review" "$app/Contents/Info.plist"
plutil -replace CFBundleExecutable -string "Review" "$app/Contents/Info.plist"
cp Assets/KRNL/* "$app/Contents/Resources/"
swiftc -j 6 -swift-version 5 -target "$(uname -m)-apple-macos14" \
    Sources/*.swift~Sources/main.swift Tests/TestDefaults.swift Tests/TestScreen.swift Tools/Review/*.swift \
    -o "$app/Contents/MacOS/Review"
"$app/Contents/MacOS/Review" "$@"
