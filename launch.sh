#!/bin/bash
# Start one ForkProof dedicated server, then fork NUM_CHILDREN children from it,
# each listening on its own UDP port (BASE_PORT, BASE_PORT+1, ...).
#
# MODE=fork      (default) one parent with -WaitAndFork, children made with fork()
# MODE=separate  NUM_CHILDREN independent servers, no forking (the comparison run)
set -uo pipefail

SERVER_DIR=${SERVER_DIR:-/home/ue/server}
BIN="$SERVER_DIR/ForkProof/Binaries/Linux/ForkProofServer"
MAP=${MAP:-/Engine/Maps/Entry}
NUM_CHILDREN=${NUM_CHILDREN:-3}
BASE_PORT=${BASE_PORT:-7777}
MODE=${MODE:-fork}
STATUS_EVERY=${STATUS_EVERY:-60}
RUN_DIR=${RUN_DIR:-/tmp/forkproof}
LOG_DIR="$RUN_DIR/logs"
CMD_DIR="$RUN_DIR/cmdline"

# -nothreading: WaitAndFork returns an error when the process has worker threads.
COMMON="-nothreading -unattended -NoCrashReports"

mkdir -p "$LOG_DIR" "$CMD_DIR"
rm -f "$LOG_DIR"/*.log

log() { echo "[launch] $(date -u +%H:%M:%S) $*"; }

# Lines copied from the server logs to stdout. LOG_FILTER=. copies everything.
LOG_FILTER=${LOG_FILTER:-'LogFork|LogForkProof|IpNetDriver listening|LoadMap|Error|Fatal|Critical|Unhandled|Join succeeded|Login request'}

# Copy a server log to stdout with a prefix, so container logs show who said what.
follow() { tail -n +1 -F "$2" 2>/dev/null | grep --line-buffered -E "$LOG_FILTER" | sed -u "s/^/[$1] /" & }
# A child's log file starts with a copy of the parent's startup log (the engine
# replays its backlog into the new file); skip it and copy from the fork onward.
follow_child() {
  tail -n +1 -F "$2" 2>/dev/null | sed -u -n '/WaitAndFork child process .* has started/,$p' \
    | grep --line-buffered -E "$LOG_FILTER" | sed -u "s/^/[$1] /" &
}

server_pids() { pgrep -f "$BIN"; pgrep '^DS-'; }

stop_all() {
  log "stop requested, sending SIGTERM to the servers"
  for p in $(server_pids); do kill -TERM "$p" 2>/dev/null; done
  for _ in $(seq 1 20); do [ -z "$(server_pids)" ] && break; sleep 0.5; done
  log "servers stopped"
  exit 0
}
trap stop_all TERM INT

port_of() { echo $((BASE_PORT + $1 - 1)); }

# Wait until a log file contains a pattern. Args: file pattern timeout_s
wait_for() {
  for _ in $(seq 1 $(( $3 * 2 ))); do
    grep -q "$2" "$1" 2>/dev/null && return 0
    sleep 0.5
  done
  return 1
}

if [ "$MODE" = "separate" ]; then
  for i in $(seq 1 "$NUM_CHILDREN"); do
    "$BIN" ForkProof "$MAP" -port=$(port_of "$i") -log -abslog="$LOG_DIR/server$i.log" $COMMON >/dev/null 2>&1 &
    log "server $i started, pid $!, port $(port_of "$i")"
    follow "server$i" "$LOG_DIR/server$i.log"
  done
else
  # One file per child, named by the child index. WaitAndFork replaces the child's
  # whole command line with this file (-WaitAndForkCmdLinePath), so it repeats the
  # map and the flags the child needs.
  for i in $(seq 1 "$NUM_CHILDREN"); do
    echo "$MAP -port=$(port_of "$i") -log -abslog=$LOG_DIR/child$i.log $COMMON" > "$CMD_DIR/$i"
  done

  "$BIN" ForkProof "$MAP" -WaitAndFork -WaitAndForkCmdLinePath="$CMD_DIR" \
    -log -abslog="$LOG_DIR/parent.log" $COMMON >/dev/null 2>&1 &
  PARENT=$!
  follow parent "$LOG_DIR/parent.log"
  log "parent started, pid $PARENT"

  if ! wait_for "$LOG_DIR/parent.log" "WaitAndFork awaiting signal" 300; then
    log "parent never became ready to fork"; exit 1
  fi
  log "parent is waiting for fork signals"

  for i in $(seq 1 "$NUM_CHILDREN"); do
    /usr/local/bin/fork-signal "$PARENT" "$i" || exit 1
    log "sent SIGRTMIN+1 value $i (port $(port_of "$i"))"
    follow_child "child$i" "$LOG_DIR/child$i.log"
  done
fi

# Report each server's pid, port and readiness, until none is left.
while true; do
  sleep "$STATUS_EVERY" & wait $!
  alive=0
  for i in $(seq 1 "$NUM_CHILDREN"); do
    if [ "$MODE" = "separate" ]; then
      pid=$(pgrep -f -- "-abslog=$LOG_DIR/server$i.log" | head -1)
    else
      pid=$(pgrep -x "DS-0000-$(printf %04x "$i")" | head -1)
    fi
    if [ -n "$pid" ]; then
      alive=$((alive + 1))
      state=$(ss -Huln "sport = :$(port_of "$i")" | grep -q . && echo listening || echo starting)
      log "status: server $i pid $pid udp port $(port_of "$i") $state"
    else
      log "status: server $i not running"
    fi
  done
  [ "$MODE" = "fork" ] && log "status: parent pid $PARENT $(kill -0 "$PARENT" 2>/dev/null && echo alive || echo gone)"
  /usr/local/bin/mem-report.sh | sed 's/^/[mem] /'
  [ "$alive" -eq 0 ] && { log "no server left, exiting"; exit 0; }
done
