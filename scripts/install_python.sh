#!/bin/bash
# Xcode build phase: copy the Python standard library, Seal's Python code, yt-dlp and the
# root certificates into the app bundle. Runs after the frameworks are embedded.
set -euo pipefail

# BeeWare's helper signs each converted extension module. Unsigned device builds (signed
# later by another tool) have no identity, so fall back to ad-hoc signing.
if [ -z "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
  export EXPANDED_CODE_SIGN_IDENTITY="-"
fi
export EXPANDED_CODE_SIGN_IDENTITY_NAME="${EXPANDED_CODE_SIGN_IDENTITY_NAME:-ad-hoc}"
export OTHER_CODE_SIGN_FLAGS="${OTHER_CODE_SIGN_FLAGS:-}"

XCF="vendor/python-ios/Python.xcframework"
source "$PROJECT_DIR/$XCF/build/utils.sh"
install_python "$XCF"

PYLIB="$CODESIGNING_FOLDER_PATH/python/lib/python3.14"
rm -rf "$PYLIB/test" "$PYLIB/idlelib" "$PYLIB/tkinter" "$PYLIB/turtledemo" "$PYLIB/ensurepip" "$PYLIB/__phello__"

APPDIR="$CODESIGNING_FOLDER_PATH/app"
mkdir -p "$APPDIR"
rsync -a --delete --exclude "__pycache__" "$PROJECT_DIR/Seal/Python/" "$APPDIR/"
cp "$PROJECT_DIR/vendor/downloads/yt-dlp" "$APPDIR/yt-dlp.zip"
cp "$PROJECT_DIR/Seal/Resources/cacert.pem" "$APPDIR/cacert.pem"
echo "Seal Python payload installed in $APPDIR"
