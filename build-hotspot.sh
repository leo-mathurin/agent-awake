#!/bin/bash
set -euo pipefail
SRC=$(cd "$(dirname "$0")" && pwd)
[ "$#" = 1 ] || { echo "Usage: ./build-hotspot.sh /chemin/agent-awake-hotspot" >&2; exit 1; }
OUTPUT=$1
APP="$(dirname "$OUTPUT")/Agent Awake Hotspot.app"
[ ! -e "$APP" ] || { echo "Le bundle de destination existe deja." >&2; exit 1; }
mkdir -p "$APP/Contents/MacOS"
/usr/bin/xcrun clang -Wall -Wextra -Werror \
  -framework CoreFoundation -framework SystemConfiguration \
  "$SRC/native/agent-awake-hotspot.c" "$SRC/native/HotspotIPC.c" -o "$OUTPUT"
/usr/bin/xcrun clang -fobjc-arc -Wall -Wextra -Werror \
  -framework Foundation -framework AppKit -framework CoreLocation \
  -framework CoreFoundation -framework SystemConfiguration -framework CoreWLAN \
  "$SRC/native/HotspotApp.m" "$SRC/native/LocationAuthorization.m" \
  "$SRC/native/HotspotIPC.c" "$SRC/native/SharingBackend.m" -o "$APP/Contents/MacOS/AgentAwakeHotspot"
install -m 644 "$SRC/native/Hotspot-Info.plist" "$APP/Contents/Info.plist"
/usr/bin/plutil -lint "$APP/Contents/Info.plist" "$SRC/local.agent-awake-hotspot.plist"
/usr/bin/codesign --force --sign - --identifier local.agent-awake.hotspot "$APP"
/usr/bin/codesign --verify --deep --strict "$APP"
