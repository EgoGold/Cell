#!/bin/bash
# Builds build/Cell.app (release by default: ./Scripts/build-app.sh [debug|release]).
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
echo "▸ Regenerating the graphics probe…"
python3 -I Tools/engine-probe/build.py
echo "▸ Regenerating Wine helpers…"
Tools/game-hotkey/build.sh
Tools/dock-name/build.sh
python3 -I Tools/webview-bridge/build.py
python3 -I Tools/steamwebhelper-wrapper/build.py
echo "▸ Building ($CONFIG)…"
swift build -c "$CONFIG" --product Cell
swift build -c "$CONFIG" --product cell-cli
BIN="$(swift build -c "$CONFIG" --show-bin-path)"

mkdir -p build .diagnostics
STAGING="$(mktemp -d "$PWD/.diagnostics/.build-app.XXXXXXXX")"
trap 'rm -rf "$STAGING"' EXIT
mkdir -p "$STAGING/Plugins"
for plugin in Plugins/*.cell; do
    CELL_HOME="$STAGING/home" "$BIN/cell-cli" plugin pack "$plugin" "$STAGING/Plugins/${plugin##*/}"
done

APP="$STAGING/Cell.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"

cp "$BIN/Cell" "$APP/Contents/MacOS/Cell"
cp "$BIN/cell-cli" "$APP/Contents/Helpers/cell"
cp Tools/game-hotkey/cell-game-hotkey "$APP/Contents/Helpers/cell-game-hotkey"
cp Resources/Info.plist "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
# Built-in plugins (the compatibility database).
cp -R "$STAGING/Plugins" "$APP/Contents/Resources/Plugins"
cp -R Docs "$APP/Contents/Resources/Docs"
# The menu bar icon (a template image: macOS tints it for light and dark menu bars).
cp Resources/StatusIcon.png "$APP/Contents/Resources/StatusIcon.png"
install -m 755 Resources/Install-Rosetta.command "$APP/Contents/Resources/Install-Rosetta.command"
cp -R Resources/es.lproj Resources/zh-Hans.lproj "$APP/Contents/Resources/"

echo "▸ Packaging the app icon…"
"$APP/Contents/Helpers/cell" internal-make-icon "$APP/Contents/Resources/AppIcon.icns" Resources/AppIcon.png

echo "▸ Signing (ad hoc)…"
# The helper and the app both run virtual machines, so both carry the virtualization entitlement.
codesign --force --sign - --entitlements Resources/Cell.entitlements "$APP/Contents/Helpers/cell" >/dev/null
codesign --force --sign - --entitlements Resources/Cell.entitlements "$APP" >/dev/null
codesign --verify --deep --strict "$APP"

# Keep the running app and Steam handoff able to read the installed bundle throughout a rebuild.
python3 -I - "$APP" "build/Cell.app" <<'PY'
import ctypes
import os
import sys

new_app, installed_app = sys.argv[1:]
if os.path.lexists(installed_app):
    rename_swap = ctypes.CDLL(None, use_errno=True).renamex_np
    rename_swap.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    if rename_swap(os.fsencode(new_app), os.fsencode(installed_app), 0x00000002) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), installed_app)
else:
    os.rename(new_app, installed_app)
PY
APP="build/Cell.app"

echo "✓ Built $APP"
echo "  Run it:       open \"$APP\""
echo "  Install it:   cp -R \"$APP\" /Applications/"
