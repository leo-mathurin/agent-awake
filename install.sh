#!/bin/bash
set -euo pipefail

WITH_HOTSPOT=0
case "${1:-}" in
  '') [ "$#" = 0 ] || exit 1 ;;
  --with-hotspot) [ "$#" = 1 ] || exit 1; WITH_HOTSPOT=1 ;;
  *) echo "Usage: sudo ./install.sh [--with-hotspot]" >&2; exit 1 ;;
esac
[ "$(id -u)" = 0 ] || { echo "Lance ce script avec sudo."; exit 1; }
OWNER=${SUDO_USER:?impossible de determiner l utilisateur appelant}
OWNER_UID=$(id -u "$OWNER")
[ "$OWNER_UID" != 0 ] || exit 1
OWNER_HOME=$(dscl . -read "/Users/$OWNER" NFSHomeDirectory | sed 's/^NFSHomeDirectory: //')
[ "${OWNER_HOME:0:1}" = / ] && [ "$OWNER_HOME" != / ] && [ -d "$OWNER_HOME" ] || exit 1
SRC=$(cd "$(dirname "$0")" && pwd)
LEASE_DIR=/Users/Shared/agent-awake/leases
APP='/Applications/Agent Awake Hotspot.app'
DAEMON_PLIST=/Library/LaunchDaemons/local.agent-awake.plist
BUILD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/agent-awake-build.XXXXXXXX")
STAGE=
USER_TRANSACTION=
MUTATING=0
APP_MUTATED=0
APP_EXISTED=0
DAEMON_WAS_RUNNING=0
FILES=(/usr/local/bin/agent-awake-hotspot /usr/local/bin/agent-awake-network
  /usr/local/bin/agent-awake-daemon /usr/local/bin/agent-awake
  /usr/local/etc/agent-awake.conf /usr/local/etc/agent-awake.conf.new "$DAEMON_PLIST")
user_manager() {
  /bin/launchctl asuser "$OWNER_UID" /usr/bin/sudo -H -u "$OWNER" \
    "$SRC/manage-hotspot-agent.sh" "$@"
}
stop_daemon() {
  if launchctl print system/local.agent-awake >/dev/null 2>&1; then
    launchctl bootout system/local.agent-awake
  fi
}
restore_files() {
  local INDEX RESULT=0
  for INDEX in "${!FILES[@]}"; do
    rm -f "${FILES[$INDEX]}" || RESULT=1
    if [ -e "$BUILD_DIR/previous/$INDEX" ] || [ -L "$BUILD_DIR/previous/$INDEX" ]; then
      cp -pP "$BUILD_DIR/previous/$INDEX" "${FILES[$INDEX]}" || RESULT=1
    fi
  done
  return "$RESULT"
}
finish() {
  local STATUS=$? RESTORE_FAILED=0
  trap - EXIT
  set +e
  if [ "$STATUS" != 0 ] && [ "$MUTATING" = 1 ]; then
    echo "Installation echouee. Restauration de la version precedente." >&2
    stop_daemon || RESTORE_FAILED=1
    if [ -n "$USER_TRANSACTION" ]; then user_manager stop "$OWNER_HOME" || RESTORE_FAILED=1; fi
    restore_files || RESTORE_FAILED=1
    if [ "$APP_MUTATED" = 1 ]; then
      if [ -d "$STAGE/previous.app" ]; then
        rm -rf "$APP" && mv "$STAGE/previous.app" "$APP" || RESTORE_FAILED=1
      elif [ "$APP_EXISTED" = 0 ]; then
        rm -rf "$APP" || RESTORE_FAILED=1
      fi
    fi
    if [ -n "$USER_TRANSACTION" ]; then
      user_manager rollback "$OWNER_HOME" "$USER_TRANSACTION" || RESTORE_FAILED=1
    fi
    if [ "$DAEMON_WAS_RUNNING" = 1 ]; then
      launchctl bootstrap system "$DAEMON_PLIST" || RESTORE_FAILED=1
    fi
  fi
  if [ "$RESTORE_FAILED" = 0 ] && [ -n "$USER_TRANSACTION" ]; then
    user_manager discard "$OWNER_HOME" "$USER_TRANSACTION" || RESTORE_FAILED=1
  fi
  if [ "$RESTORE_FAILED" = 0 ]; then
    [ -z "$STAGE" ] || rm -rf "$STAGE"
    rm -rf "$BUILD_DIR"
  else
    echo "Restauration ou nettoyage incomplet. Sauvegardes conservees dans $BUILD_DIR et $STAGE." >&2
    STATUS=1
  fi
  exit "$STATUS"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' HUP TERM
"$SRC/build-hotspot.sh" "$BUILD_DIR/agent-awake-hotspot"
for SCRIPT in agent-awake agent-awake-daemon agent-awake-network manage-hotspot-agent.sh; do
  /bin/bash -n "$SRC/$SCRIPT"
done
/usr/bin/plutil -lint "$SRC/local.agent-awake.plist" "$SRC/local.agent-awake-hotspot.plist"
trusted_directory() {
  local DIRECTORY_UID DIRECTORY_MODE
  [ ! -L "$1" ] || return 1
  [ -e "$1" ] || return 0
  [ -d "$1" ] || return 1
  read -r DIRECTORY_UID DIRECTORY_MODE < <(stat -f '%u %Lp' "$1")
  [ "$DIRECTORY_UID" = 0 ] && [ "$((8#$DIRECTORY_MODE & 022))" = 0 ]
}
for DIRECTORY in /usr /usr/local /usr/local/bin /usr/local/etc; do
  trusted_directory "$DIRECTORY" || { echo "Repertoire systeme non protege : $DIRECTORY" >&2; exit 1; }
done
[ ! -L /Users/Shared/agent-awake ] && [ ! -L "$LEASE_DIR" ] || exit 1
if [ "$WITH_HOTSPOT" = 1 ]; then
  [ ! -L /Applications ] && [ "$(stat -f %u /Applications)" = 0 ] || exit 1
  [ ! -L "$APP" ] || exit 1
  if [ -e "$APP" ]; then
    [ -d "$APP" ] && [ "$(stat -f %u "$APP")" = 0 ] || exit 1
    APP_EXISTED=1
  fi
fi
if launchctl print system/local.agent-awake >/dev/null 2>&1; then
  [ -f "$DAEMON_PLIST" ] || exit 1
  DAEMON_WAS_RUNNING=1
fi
if [ "$WITH_HOTSPOT" = 1 ]; then
  USER_TRANSACTION=$(user_manager prepare "$OWNER_HOME" < "$SRC/local.agent-awake-hotspot.plist")
  STAGE=$(mktemp -d /Applications/.agent-awake-hotspot.XXXXXXXX)
  /usr/bin/ditto "$BUILD_DIR/Agent Awake Hotspot.app" "$STAGE/Agent Awake Hotspot.app"
  chown -R root:wheel "$STAGE"
  chmod -R go-w "$STAGE"
fi
mkdir "$BUILD_DIR/previous"
for INDEX in "${!FILES[@]}"; do
  if [ -e "${FILES[$INDEX]}" ] || [ -L "${FILES[$INDEX]}" ]; then
    cp -pP "${FILES[$INDEX]}" "$BUILD_DIR/previous/$INDEX"
  fi
done
MUTATING=1
stop_daemon
if [ "$WITH_HOTSPOT" = 1 ]; then user_manager stop "$OWNER_HOME"; fi

echo "--> binaires"
install -d -m 755 -o root -g wheel /usr/local /usr/local/bin
install -m 755 -o root -g wheel "$BUILD_DIR/agent-awake-hotspot" /usr/local/bin/agent-awake-hotspot
install -m 755 -o root -g wheel "$SRC/agent-awake-network" /usr/local/bin/agent-awake-network
install -m 755 -o root -g wheel "$SRC/agent-awake-daemon" /usr/local/bin/agent-awake-daemon
install -m 755 -o root -g wheel "$SRC/agent-awake" /usr/local/bin/agent-awake
if [ "$WITH_HOTSPOT" = 1 ]; then
  APP_MUTATED=1
  if [ -e "$APP" ]; then mv "$APP" "$STAGE/previous.app"; fi
  mv "$STAGE/Agent Awake Hotspot.app" "$APP"
fi

echo "--> configuration"
install -d -m 755 /usr/local/etc
if [ -f /usr/local/etc/agent-awake.conf ]; then
  echo "    conf existante conservee (nouvelle version en .conf.new)"
  install -m 644 "$SRC/agent-awake.conf" /usr/local/etc/agent-awake.conf.new
else
  install -m 644 "$SRC/agent-awake.conf" /usr/local/etc/agent-awake.conf
fi

echo "--> repertoire de leases (ecrivable par $OWNER uniquement)"
install -d -m 755 -o "$OWNER" /Users/Shared/agent-awake
install -d -m 700 -o "$OWNER" "$LEASE_DIR"
if [ "$WITH_HOTSPOT" = 1 ]; then
  user_manager commit "$OWNER_HOME" "$USER_TRANSACTION"
fi

echo "--> journal"
touch /var/log/agent-awake.log /var/log/agent-awake.err
chmod 644 /var/log/agent-awake.log /var/log/agent-awake.err

echo "--> LaunchDaemon"
install -m 644 -o root -g wheel "$SRC/local.agent-awake.plist" \
  "$DAEMON_PLIST"
launchctl bootstrap system "$DAEMON_PLIST"
launchctl enable system/local.agent-awake
MUTATING=0

echo "Installe. Verifie avec : agent-awake status"
if [ "$WITH_HOTSPOT" = 1 ]; then
  echo "Ouvre Agent Awake Hotspot dans ta session pour autoriser uniquement la localisation."
fi
