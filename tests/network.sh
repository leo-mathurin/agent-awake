#!/bin/bash
set -euo pipefail

SRC=$(cd "$(dirname "$0")/.." && pwd)
SUITE_ROOT=$(mktemp -d "$SRC/tests/.network.XXXXXXXX")
export PATH="$SRC/tests/fakes:$PATH"
[ "$(command -v networksetup)" = "$SRC/tests/fakes/networksetup" ]
[ "$(command -v pmset)" = "$SRC/tests/fakes/pmset" ]
# shellcheck source=agent-awake-network
. "$SRC/agent-awake-network"
case_number=0
daemon_pid=
race_worker_pid=
unrelated_pid=
initialized=0

cleanup() {
  if [ -n "$daemon_pid" ]; then
    kill -TERM "$daemon_pid" 2>/dev/null || true
    wait "$daemon_pid" 2>/dev/null || true
  fi
  if [ -n "$race_worker_pid" ]; then
    kill -TERM "$race_worker_pid" 2>/dev/null || true
  fi
  if [ -n "$unrelated_pid" ]; then
    kill -TERM "$unrelated_pid" 2>/dev/null || true
    wait "$unrelated_pid" 2>/dev/null || true
  fi
  [ "$initialized" = 0 ] || network_cleanup
  rm -rf "$SUITE_ROOT"
}
trap cleanup EXIT
trap 'exit 1' INT TERM
fail() { printf 'FAIL %s\n' "$*" >&2; cat "$TEST_ROOT/log" >&2; exit 1; }
log() { printf '%s\n' "$*" >> "$TEST_ROOT/log"; }
count() { awk -v pattern="$1" '$0 ~ pattern {n++} END {print n+0}' "$TEST_ROOT/calls"; }
assert_count() { [ "$(count "$1")" = "$2" ] || fail "$1 attendu $2, obtenu $(count "$1")"; }
assert_log() { grep -Fq "$1" "$TEST_ROOT/log" || fail "journal absent, $1"; }
assert_dead() {
  local i
  for (( i=0; i<100; i++ )); do
    kill -0 "$1" 2>/dev/null || return 0
    /bin/sleep 0.01
  done
  fail "commande encore vivante, pid=$1"
}

new_case() {
  [ "$initialized" = 0 ] || network_cleanup
  case_number=$(( case_number + 1 ))
  export TEST_ROOT="$SUITE_ROOT/$case_number"
  export TMPDIR="$TEST_ROOT/tmp"
  mkdir -p "$TMPDIR" "$TEST_ROOT/leases"
  : > "$TEST_ROOT/calls"
  : > "$TEST_ROOT/log"
  printf '%s\n' "$1" > "$TEST_ROOT/probe_mode"
  printf 'success\n' > "$TEST_ROOT/join_mode"
  printf 'Nominal\n' > "$TEST_ROOT/thermal"
  printf "Now drawing from 'AC Power'\n -InternalBattery-0 80%%; charged\n" > "$TEST_ROOT/battery"
  mkdir -p "$TEST_ROOT/bin"
  cp "$SRC/agent-awake-daemon" "$SRC/agent-awake-network" "$TEST_ROOT/bin/"
  cp "$SRC/tests/fakes/agent-awake-hotspot" "$TEST_ROOT/bin/agent-awake-hotspot"
  DAEMON_DIR="$TEST_ROOT/bin"
  LEASE_DIR="$TEST_ROOT/leases"
  HOTSPOT_ENABLED=1 HOTSPOT_DEVICE_NAME='Test iPhone'
  HOTSPOT_PROBE_INTERVAL=15 HOTSPOT_FAILURE_ROUNDS=3 HOTSPOT_RETRY_INTERVAL=300 HOTSPOT_JOIN_TIMEOUT=20
  POLL_INTERVAL=15
  network_init
  initialized=1
}

settle() {
  local i
  for (( i=0; i<200; i++ )); do
    network_tick "$1" "$2"
    if [ -z "$(jobs -pr)" ]; then
      network_tick "$1" "$2"
      [ -n "$(jobs -pr)" ] || return 0
    fi
    /bin/sleep 0.01
  done
}

await_file() {
  local i
  for (( i=0; i<200; i++ )); do
    [ ! -s "$1" ] || return 0
    network_tick 1 "$2"
    /bin/sleep 0.01
  done
  fail "fichier attendu, $1"
}

outage_rounds() {
  settle 1 0
  settle 1 15
  assert_count '^join ' 0
  settle 1 30
}

new_case outage
settle 0 0
assert_count '^probe ' 0
HOTSPOT_ENABLED=0
network_init
settle 1 0
assert_count '^probe ' 0
printf 'PASS inactive et desactive\n'

for mode in healthy one_healthy one_healthy_no_lf; do
  new_case "$mode"
  settle 1 0
  settle 1 15
  settle 1 30
  assert_count '^probe primary$' 3
  assert_count '^join ' 0
done
printf 'PASS une sonde saine suffit, corps Apple avec ou sans LF\n'

new_case outage
settle 1 0
printf 'healthy\n' > "$TEST_ROOT/probe_mode"
settle 1 15
printf 'outage\n' > "$TEST_ROOT/probe_mode"
settle 1 30
settle 1 45
assert_count '^join ' 0
settle 1 60
assert_count '^join Test iPhone$' 1
assert_log 'Internet toujours indisponible apres tentative hotspot'
if grep -Fq 'Internet retabli' "$TEST_ROOT/log"; then fail 'code de sortie confondu avec Internet'; fi
printf 'PASS panne transitoire puis trois echecs consecutifs, activation native\n'

for mode in captive redirect wrong204 extra_lf; do
  new_case "$mode"
  outage_rounds
  assert_count '^join Test iPhone$' 1
done
printf 'PASS portail captif, redirection et corps incorrects\n'

for mode in fail fail2; do
  new_case outage
  printf '%s\n' "$mode" > "$TEST_ROOT/join_mode"
  : > "$TEST_ROOT/join_online"
  outage_rounds
  assert_log 'commande hotspot en echec, verification Internet'
  assert_log 'Internet retabli apres tentative hotspot'
done
printf 'PASS Internet verifie meme apres un echec de connexion\n'

new_case outage
rm "$DAEMON_DIR/agent-awake-hotspot"
network_init
settle 1 0
assert_count '^probe ' 0
assert_log 'helper natif absent'
printf 'PASS helper natif absent, secours desactive sans sonde\n'

new_case outage
outage_rounds
assert_count '^join ' 1
settle 0 31
settle 1 50
settle 1 65
settle 1 80
assert_count '^join ' 1
settle 1 330
assert_count '^join ' 2
printf 'PASS cooldown conserve apres reactivation\n'

new_case outage
printf 'stall\n' > "$TEST_ROOT/join_mode"
outage_rounds
await_file "$TEST_ROOT/stalled_pid" 30
stalled_pid=$(cat "$TEST_ROOT/stalled_pid")
network_tick 1 50
assert_dead "$stalled_pid"
assert_log 'delai du worker reseau depasse (joining)'
settle 1 65
assert_count '^join ' 1
printf 'PASS connexion bornee a 20 secondes, sans nouvelle tentative immediate\n'

new_case outage
printf 'stall\n' > "$TEST_ROOT/join_mode"
outage_rounds
await_file "$TEST_ROOT/stalled_pid" 30
stalled_pid=$(cat "$TEST_ROOT/stalled_pid")
network_tick 0 31
assert_dead "$stalled_pid"
settle 0 400
assert_count '^join ' 1
printf 'PASS annulation de connexion sans activite\n'

for setting in name missing numeric; do
  new_case outage
  case "$setting" in
    name) HOTSPOT_DEVICE_NAME=$'iPhone\ncommande' ;;
    missing) HOTSPOT_DEVICE_NAME= ;;
    numeric) HOTSPOT_PROBE_INTERVAL='1+1' ;;
  esac
  network_init
  settle 1 0
  assert_count '^probe ' 0
  assert_log 'hotspot desactive'
done
printf 'PASS configuration invalide sans commande reseau\n'

new_case stall
network_tick 1 0
await_file "$TEST_ROOT/stalled_pid" 0
stalled_pid=$(cat "$TEST_ROOT/stalled_pid")
network_tick 1 12
assert_dead "$stalled_pid"
settle 1 13
assert_count '^probe primary$' 1
assert_count '^join ' 0
rm -f "$TEST_ROOT/stalled_pid"
network_tick 1 27
await_file "$TEST_ROOT/stalled_pid" 27
stalled_pid=$(cat "$TEST_ROOT/stalled_pid")
network_tick 0 27
assert_dead "$stalled_pid"
assert_count '^probe primary$' 2
printf 'PASS worker de sonde bloque, annulation et nouvelle sonde differee\n'

start_daemon() {
  local threshold=$1 ttl=${2:-600} executable=${3:-$TEST_ROOT/bin/agent-awake-daemon} poll=${4:-1}
  [ "$executable" != "$SRC/agent-awake-daemon" ] || executable="$TEST_ROOT/bin/agent-awake-daemon"
  cat > "$TEST_ROOT/conf" <<CONF
LEASE_DIR="$TEST_ROOT/leases"
CONTROL_FIFO="$TEST_ROOT/control.fifo"
LOG_FILE="$TEST_ROOT/log"
POLL_INTERVAL=$poll
LEASE_TTL=$ttl
RELEASE_GRACE=30
THERMAL_COOLDOWN=1
HOTSPOT_ENABLED=1
HOTSPOT_DEVICE_NAME="Test iPhone"
HOTSPOT_PROBE_INTERVAL=1
HOTSPOT_FAILURE_ROUNDS=$threshold
HOTSPOT_RETRY_INTERVAL=300
HOTSPOT_JOIN_TIMEOUT=20
CONF
  printf '0 integration\n' > "$TEST_ROOT/leases/integration"
  AGENT_AWAKE_CONF="$TEST_ROOT/conf" "$executable" > "$TEST_ROOT/stdout" 2> "$TEST_ROOT/stderr" &
  daemon_pid=$!
}

await_daemon() {
  local pattern=$1 file=$2 attempts=${3:-150} i
  for (( i=0; i<attempts; i++ )); do
    grep -Fq "$pattern" "$file" 2>/dev/null && return 0
    kill -0 "$daemon_pid" 2>/dev/null || fail "daemon arrete, $(cat "$TEST_ROOT/stderr")"
    /bin/sleep 0.05
  done
  fail "daemon, evenement absent $pattern"
}

stop_daemon() {
  kill -TERM "$daemon_pid"
  wait "$daemon_pid"
  daemon_pid=
  if compgen -G "$TMPDIR/agent-awake-network.*" > /dev/null; then
    fail 'repertoire du worker conserve apres arret'
  fi
}

new_case outage
printf 'stall\n' > "$TEST_ROOT/join_mode"
start_daemon 1
await_daemon 'join Test iPhone' "$TEST_ROOT/calls"
await_daemon '' "$TEST_ROOT/stalled_pid"
stalled_pid=$(cat "$TEST_ROOT/stalled_pid")
printf 'Heavy\n' > "$TEST_ROOT/thermal"
await_daemon 'VEILLE AUTORISEE <- thermique:Heavy' "$TEST_ROOT/log"
await_daemon 'worker reseau annule' "$TEST_ROOT/log"
assert_dead "$stalled_pid"
printf 'stall\n' > "$TEST_ROOT/probe_mode"
printf 'Nominal\n' > "$TEST_ROOT/thermal"
rm -f "$TEST_ROOT/stalled_pid"
await_daemon '' "$TEST_ROOT/stalled_pid"
stalled_pid=$(cat "$TEST_ROOT/stalled_pid")
printf "Now drawing from 'Battery Power'\n -InternalBattery-0 9%%; discharging\n" > "$TEST_ROOT/battery"
await_daemon 'VEILLE AUTORISEE <- batterie:9%' "$TEST_ROOT/log"
for (( i=0; i<50; i++ )); do
  kill -0 "$stalled_pid" 2>/dev/null || break
  /bin/sleep 0.01
done
assert_dead "$stalled_pid"
printf "Now drawing from 'AC Power'\n -InternalBattery-0 80%%; charged\n" > "$TEST_ROOT/battery"
rm -f "$TEST_ROOT/stalled_pid"
await_daemon '' "$TEST_ROOT/stalled_pid"
stalled_pid=$(cat "$TEST_ROOT/stalled_pid")
stop_daemon
assert_dead "$stalled_pid"
[ ! -e "$TEST_ROOT/control.fifo" ] || fail 'FIFO conserve apres arret'
[ "$(tail -1 "$TEST_ROOT/calls")" = 'sleep 0' ] || fail 'veille non rendue a arret'
printf 'PASS daemon reel, thermique et batterie pendant blocage, annulation a arret\n'

new_case stall
printf 'Heavy\n' > "$TEST_ROOT/thermal"
start_daemon 3 600 "$SRC/agent-awake-daemon" 15
await_daemon 'thermal Heavy' "$TEST_ROOT/calls"
await_daemon '' "$TEST_ROOT/stalled_pid"
stalled_pid=$(cat "$TEST_ROOT/stalled_pid")
/bin/sleep 3
printf 'Nominal\n' > "$TEST_ROOT/thermal"
assert_count '^thermal ' 1
kill -0 "$stalled_pid" 2>/dev/null || fail 'sonde bloquee arretee pendant un pic thermique bref'
assert_count '^sleep 0$' 1
await_daemon 'thermal Nominal' "$TEST_ROOT/calls" 400
assert_count '^thermal ' 2
assert_count '^sleep 0$' 1
assert_log 'pression thermique Heavy (1/2)'
printf "Now drawing from 'Battery Power'\n -InternalBattery-0 9%%; discharging\n" > "$TEST_ROOT/battery"
await_daemon 'VEILLE AUTORISEE <- batterie:9%' "$TEST_ROOT/log"
assert_count '^thermal ' 2
stop_daemon
printf 'PASS cadence thermique de 15 secondes, pic bref sans cooldown, batterie reactive\n'

new_case outage
printf 'stall\n' > "$TEST_ROOT/join_mode"
cat > "$TEST_ROOT/race-env" <<'ENV'
set -T
trap 'if [ "$BASH_COMMAND" = '\''network_worker_pid=$!'\'' ] && [ "$phase" = joining ]; then
  trap - DEBUG
  race_worker_pid=$!
  printf "%s\n" "$race_worker_pid" > "$TEST_ROOT/race_worker_pid"
  for (( race_wait=0; race_wait<200; race_wait++ )); do
    [ ! -s "$TEST_ROOT/stalled_pid" ] || break
    /bin/sleep 0.01
  done
  [ -s "$TEST_ROOT/stalled_pid" ] || exit 91
  kill -0 "$race_worker_pid" || exit 92
  kill -0 "$(cat "$TEST_ROOT/stalled_pid")" || exit 93
  [ -z "$network_worker_pid" ] || exit 94
  printf "TERM\n" > "$TEST_ROOT/race_injected"
  kill -TERM "$$"
fi' DEBUG
ENV
/bin/sleep 60 &
unrelated_pid=$!
export BASH_ENV="$TEST_ROOT/race-env"
start_daemon 1
unset BASH_ENV
await_daemon TERM "$TEST_ROOT/race_injected"
wait "$daemon_pid"
daemon_pid=
race_worker_pid=$(cat "$TEST_ROOT/race_worker_pid")
assert_dead "$race_worker_pid"
race_worker_pid=
assert_dead "$(cat "$TEST_ROOT/stalled_pid")"
kill -0 "$unrelated_pid" 2>/dev/null || fail 'processus externe arrete par le daemon'
kill -TERM "$unrelated_pid"
wait "$unrelated_pid" 2>/dev/null || true
unrelated_pid=
if compgen -G "$TMPDIR/agent-awake-network.*" > /dev/null; then
  fail 'repertoire du worker conserve apres TERM avant affectation du PID'
fi
[ ! -e "$TEST_ROOT/control.fifo" ] || fail 'FIFO conserve apres TERM avant affectation du PID'
[ "$(tail -1 "$TEST_ROOT/calls")" = 'sleep 0' ] || fail 'veille non rendue apres TERM avant affectation du PID'
printf 'PASS TERM avant affectation du PID, worker et commande enfant arretes\n'

new_case stall
start_daemon 3
await_daemon '' "$TEST_ROOT/stalled_pid"
stalled_pid=$(cat "$TEST_ROOT/stalled_pid")
AGENT_AWAKE_LEASE_DIR="$TEST_ROOT/leases" AGENT_AWAKE_CONTROL_FIFO="$TEST_ROOT/control.fifo" \
  "$SRC/agent-awake" release integration
await_daemon 'worker reseau annule' "$TEST_ROOT/log"
assert_dead "$stalled_pid"
assert_count '^join ' 0
assert_log 'temporisation de 30s'
AGENT_AWAKE_LEASE_DIR="$TEST_ROOT/leases" "$SRC/agent-awake" heartbeat integration
[ ! -f "$TEST_ROOT/leases/integration" ] || fail 'heartbeat ressuscite un lease'
stop_daemon
printf 'PASS release via CLI et FIFO, grace sans secours, heartbeat sans resurrection\n'

new_case stall
start_daemon 3 2
await_daemon '' "$TEST_ROOT/stalled_pid"
stalled_pid=$(cat "$TEST_ROOT/stalled_pid")
await_daemon 'lease perime supprime' "$TEST_ROOT/log"
await_daemon 'worker reseau annule' "$TEST_ROOT/log"
assert_dead "$stalled_pid"
assert_count '^join ' 0
stop_daemon
printf 'PASS expiration TTL inchangee pendant la panne\n'

new_case outage
mkdir -p "$TEST_ROOT/missing-bin"
cp "$SRC/agent-awake-daemon" "$TEST_ROOT/missing-bin/agent-awake-daemon"
start_daemon 1 600 "$TEST_ROOT/missing-bin/agent-awake-daemon"
await_daemon 'EVEIL ACTIF' "$TEST_ROOT/log"
assert_log 'helper reseau absent'
assert_count '^probe ' 0
assert_count '^join ' 0
stop_daemon
printf 'PASS helper absent, gestion de veille conservee\n'

for calls in "$SUITE_ROOT"/*/calls; do
  if ! awk '/^unexpected networksetup/{exit 1}
    /^unexpected helper/{exit 1}
    /^join / && $0 != "join Test iPhone"{exit 1}' "$calls"; then
    fail 'commande reseau inattendue ou restauration'
  fi
done
printf 'PASS aucune restauration Wi-Fi\n'
