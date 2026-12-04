#!/bin/zsh
# Renders the App Store screenshots: index.html is one 13200×2868 panorama, cut into ten 1320×2868 (6.9-inch) slides.
# The raw captures in img/ come from a debug build launched with -demo YES (see Model.init), a seeded history, light
# appearance and a 9:41 status bar. Keyboard and share-toast captures are 1320 wide (6.9-inch); the rest are 1179 wide
# (6.1-inch) and are fitted to the frame (object-fit: cover) without stretching; IW in index.html lists the widths.
# Needs Google Chrome and network access for the Instrument Serif font.
set -e
cd "${0:A:h}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless=new --disable-gpu --hide-scrollbars \
  --force-device-scale-factor=1 --allow-file-access-from-files --virtual-time-budget=8000 --window-size=13200,2868 \
  --user-data-dir="$tmp/chrome" --screenshot="$tmp/pano.png" "file://$PWD/index.html" 2>/dev/null
swiftc -O slice.swift -o "$tmp/slice"
"$tmp/slice" "$tmp/pano.png" "$tmp"
names=(1-any-computer 2-polish-editor 3-polish-style 4-polish-privacy 5-link-in-one-tap 6-keyboard 7-library 8-share 9-peek 10-private)
# Clear slides from older layouts so only this set is uploaded.
rm -f ../screenshots/*.png
for i in {1..${#names}}; do mv "$tmp/$i.png" "../screenshots/${names[$i]}.png"; done
echo "Wrote ${#names} screenshots to iOS/AppStore/screenshots"
