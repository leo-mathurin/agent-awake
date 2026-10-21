#!/bin/bash
set -euo pipefail
[ "$(id -u)" != 0 ] || { echo "Cette commande exige une session utilisateur." >&2; exit 1; }
[ "$#" -ge 2 ] && [ "$#" -le 3 ] || exit 1
ACTION=$1
USER_HOME=$2
[ "$USER_HOME" = "$HOME" ] && [ -d "$USER_HOME" ] && [ ! -L "$USER_HOME" ] || exit 1
LABEL=local.agent-awake-hotspot
DOMAIN="gui/$(id -u)"
DIRECTORY="$USER_HOME/Library/LaunchAgents"
PLIST="$DIRECTORY/$LABEL.plist"
validate_paths() {
  [ ! -L "$USER_HOME/Library" ] && [ ! -L "$DIRECTORY" ] && [ ! -L "$PLIST" ] || return 1
  [ ! -e "$PLIST" ] || [ -f "$PLIST" ]
}
transaction_directory() {
  [ "$#" = 1 ] || return 1
  case "$1" in
    .agent-awake-hotspot.*) ;;
    *) return 1 ;;
  esac
  case "$1" in */*) return 1 ;; esac
  TRANSACTION="$DIRECTORY/$1"
  validate_paths && [ -d "$TRANSACTION" ] && [ ! -L "$TRANSACTION" ]
}
stop_job() {
  if /bin/launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
    /bin/launchctl bootout "$DOMAIN/$LABEL"
  fi
}
case "$ACTION" in
  stop) [ "$#" = 2 ]; stop_job ;;
  prepare)
    [ "$#" = 2 ]
    validate_paths
    mkdir -p "$DIRECTORY"
    TRANSACTION=$(mktemp -d "$DIRECTORY/.agent-awake-hotspot.XXXXXXXX")
    trap 'rm -rf "$TRANSACTION"' EXIT
    cat > "$TRANSACTION/next.plist"
    chmod 644 "$TRANSACTION/next.plist"
    /usr/bin/plutil -lint "$TRANSACTION/next.plist" >&2
    if [ -e "$PLIST" ]; then cp -p "$PLIST" "$TRANSACTION/previous.plist"; fi
    if /bin/launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
      [ -f "$TRANSACTION/previous.plist" ] || exit 1
      touch "$TRANSACTION/was-running"
    fi
    trap - EXIT
    printf '%s\n' "${TRANSACTION##*/}"
    ;;
  commit)
    [ "$#" = 3 ]
    transaction_directory "$3"
    stop_job
    mv -f "$TRANSACTION/next.plist" "$PLIST"
    /bin/launchctl bootstrap "$DOMAIN" "$PLIST"
    ;;
  rollback)
    [ "$#" = 3 ]
    transaction_directory "$3"
    stop_job
    rm -f "$PLIST"
    if [ -e "$TRANSACTION/previous.plist" ]; then cp -p "$TRANSACTION/previous.plist" "$PLIST"; fi
    if [ -e "$TRANSACTION/was-running" ]; then /bin/launchctl bootstrap "$DOMAIN" "$PLIST"; fi
    ;;
  discard)
    [ "$#" = 3 ]
    transaction_directory "$3"
    rm -rf "$TRANSACTION"
    ;;
  remove)
    [ "$#" = 2 ]
    stop_job
    validate_paths
    rm -f "$PLIST"
    LEASE=/Users/Shared/agent-awake/leases
    [ ! -L "$LEASE" ] || exit 1
    for FILE in "$LEASE/.hotspot.sock" "$LEASE/.hotspot.lock"; do
      [ ! -L "$FILE" ] || exit 1
      if [ -e "$FILE" ]; then
        [ "$(stat -f %u "$FILE")" = "$(id -u)" ] || exit 1
        rm -f "$FILE"
      fi
    done
    ;;
  *) exit 1 ;;
esac
