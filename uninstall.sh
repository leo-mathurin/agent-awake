#!/bin/bash
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "Lance ce script avec sudo."; exit 1; }
OWNER=${SUDO_USER:?impossible de determiner l utilisateur appelant}
OWNER_UID=$(id -u "$OWNER")
[ "$OWNER_UID" != 0 ] || exit 1
OWNER_HOME=$(dscl . -read "/Users/$OWNER" NFSHomeDirectory | sed 's/^NFSHomeDirectory: //')
SRC=$(cd "$(dirname "$0")" && pwd)
if launchctl print system/local.agent-awake >/dev/null 2>&1; then
  launchctl bootout system/local.agent-awake
fi
/bin/launchctl asuser "$OWNER_UID" /usr/bin/sudo -H -u "$OWNER" \
  "$SRC/manage-hotspot-agent.sh" remove "$OWNER_HOME"
APP='/Applications/Agent Awake Hotspot.app'
[ ! -L "$APP" ] || exit 1
if [ -e "$APP" ]; then
  [ -d "$APP" ] && [ "$(stat -f %u "$APP")" = 0 ] || exit 1
  rm -rf "$APP"
fi
rm -f /Library/LaunchDaemons/local.agent-awake.plist
rm -f /usr/local/bin/agent-awake-daemon /usr/local/bin/agent-awake /usr/local/bin/agent-awake-network /usr/local/bin/agent-awake-hotspot
rm -rf /Users/Shared/agent-awake
pmset -a disablesleep 0
echo "Desinstalle. disablesleep remis a 0."
echo "La conf (/usr/local/etc/agent-awake.conf) et les journaux sont conserves."
