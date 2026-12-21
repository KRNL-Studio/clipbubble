#!/bin/zsh
# Builds and signs ClipBubble.app at the path given (default ./ClipBubble.app).
# Local builds can use Apple Development to keep macOS permissions across rebuilds.
set -e
cd "$(dirname "$0")"
APP=${1:-ClipBubble.app}
# Certificates can share a name, so this signs by fingerprint. The login keychain comes first: another one may belong to
# another app, or be locked.
LOGIN=$(security login-keychain | sed 's/^ *"\(.*\)"$/\1/')
IDENTITIES=$(security find-identity -v -p codesigning "$LOGIN"; security find-identity -v -p codesigning)
# Prints "<fingerprint> <name>" of the first certificate of this kind.
identity() { sed -n "s/^ *[0-9]*) \([0-9A-F]*\) \"\($1: .*\)\"/\1 \2/p" <<< "$IDENTITIES" | head -1 }
ID=$(identity "Developer ID Application")
SIGN_OPTIONS=()
if [[ -n $ID ]]; then
  SIGN_OPTIONS+=(--options runtime)
fi
if [[ -v CLIPBUBBLE_TIMESTAMP ]]; then
  if [[ -n $ID ]]; then
    SIGN_OPTIONS+=(--timestamp)
  elif [[ -z $CLIPBUBBLE_ALLOW_ADHOC ]]; then
    echo "No Developer ID Application identity in the keychain for release signing." >&2
    exit 1
  fi
elif [[ -z $ID ]]; then
  ID=$(identity "Apple Development")
fi
rm -rf $APP && mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
cp Info.plist $APP/Contents/
cp Assets/AppIcon.icns Assets/KRNL/* $APP/Contents/Resources/
# The Linux app ships inside, so Settings can set up Linux hosts over SSH.
mkdir -p $APP/Contents/Resources/linux
cp -R Linux/clipbubble Linux/extension Linux/install.sh Linux/clipbubble.service $APP/Contents/Resources/linux/
find $APP/Contents/Resources/linux -name __pycache__ -prune -exec rm -rf {} +
sed -n 's/^VERSION = "\(.*\)"/\1/p' Linux/clipbubble/engine.py > $APP/Contents/Resources/linux/VERSION
BIN=$APP/Contents/MacOS/ClipBubble
BUILD=(-O -wmo -num-threads $(sysctl -n hw.ncpu) -swift-version 5)
if [[ -v CLIPBUBBLE_TIMESTAMP ]]; then
  # A release runs on Intel Macs too. Dev builds skip the second slice to stay quick.
  slices=()
  for arch in arm64 x86_64; do
    swiftc $BUILD -target $arch-apple-macos14 Sources/*.swift -o $BIN.$arch &
    slices+=($!)
  done
  for slice in $slices; do wait $slice; done
  lipo -create $BIN.arm64 $BIN.x86_64 -output $BIN
  rm $BIN.arm64 $BIN.x86_64
else
  swiftc $BUILD -target $(uname -m)-apple-macos14 Sources/*.swift -o $BIN
fi
if [[ -n $ID ]]; then
  codesign --force "${SIGN_OPTIONS[@]}" -s "${ID%% *}" "$APP"
  echo "Signed with ${ID#* } (${ID%% *})"
else
  codesign --force -s - $APP
  echo "Signed ad hoc (-). macOS may ask for ClipBubble's permissions again for this build."
fi
