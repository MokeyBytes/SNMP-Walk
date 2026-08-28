#!/usr/bin/env bash
# The offline lab: an SNMP agent on 127.0.0.1:11161 seeded with a
# simulated Catalyst 9300 stack. See docs/08-the-offline-lab.md.
#
# Usage:
#   lab/lab.sh up       Start the agent (creates a venv on first run).
#   lab/lab.sh down     Stop the agent. Succeeds even if it isn't running.
#   lab/lab.sh status   Report whether the agent is running.
#
# 11161 is deliberately unprivileged: binding 161 needs root, and this
# lab never asks for it.

set -euo pipefail

LAB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DATA_DIR="$LAB_DIR/data"
FIXTURE_FILE="$DATA_DIR/c9300-stack.snmprec"
RUN_DIR="$LAB_DIR/run"
SERVE_DIR="$RUN_DIR/serve"
VENV_DIR="$LAB_DIR/.venv"
PID_FILE="$RUN_DIR/lab.pid"
LOG_FILE="$RUN_DIR/lab.log"
REQUIREMENTS="$LAB_DIR/requirements.txt"
LAB_COMMUNITY="public"

LAB_HOST="${LAB_HOST:-127.0.0.1}"
LAB_PORT="${LAB_PORT:-11161}"

log() {
    printf '%s\n' "$*" >&2
}

pid_is_running() {
    local pid="$1"
    [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null
}

current_pid() {
    if [[ -f "$PID_FILE" ]]; then
        cat "$PID_FILE"
    fi
}

stop_pid() {
    # Best-effort stop of a given pid, waiting briefly for a clean exit
    # before escalating. Used both by `down` and by `up`'s own failure
    # path, so a responder that started but never became reachable is
    # never left behind as an orphan.
    local pid="$1"
    kill "$pid" 2>/dev/null || true
    local tries=20
    while pid_is_running "$pid" && (( tries > 0 )); do
        sleep 0.25
        tries=$((tries - 1))
    done
    if pid_is_running "$pid"; then
        kill -9 "$pid" 2>/dev/null || true
    fi
}

ensure_venv() {
    if [[ ! -x "$VENV_DIR/bin/snmpsim-command-responder" ]]; then
        log "lab: creating virtualenv and installing snmpsim (first run only)..."
        python3 -m venv "$VENV_DIR"
        "$VENV_DIR/bin/pip" install --quiet --upgrade pip
        "$VENV_DIR/bin/pip" install --quiet -r "$REQUIREMENTS"
    fi
}

wait_for_agent() {
    # Poll with a real SNMP GET when net-snmp is on PATH, since that is
    # the same client the demonstration and tests use; otherwise fall
    # back to a fixed grace period, since UDP has no connect-time
    # failure to poll on.
    local tries=20
    if command -v snmpget >/dev/null 2>&1; then
        while (( tries > 0 )); do
            if snmpget -v2c -c "$LAB_COMMUNITY" -t 1 -r 0 -Oqv \
                "${LAB_HOST}:${LAB_PORT}" 1.3.6.1.2.1.1.1.0 >/dev/null 2>&1; then
                return 0
            fi
            tries=$((tries - 1))
            sleep 0.25
        done
        log "lab: agent did not answer within the startup window; see $LOG_FILE"
        return 1
    else
        sleep 1
    fi
}

stage_fixture() {
    # snmpsim-command-responder derives the SNMPv1/v2c community name
    # from a data file's own basename (relative to --data-dir), not from
    # any option on the command line. The tracked fixture is named for
    # what it contains (c9300-stack.snmprec, per this slice's brief);
    # community "public" therefore requires serving a copy named for the
    # community instead, kept entirely under the gitignored run
    # directory so the tracked fixture path never changes. See
    # docs/08-the-offline-lab.md.
    mkdir -p "$SERVE_DIR"
    cp "$FIXTURE_FILE" "$SERVE_DIR/${LAB_COMMUNITY}.snmprec"
}

cmd_up() {
    mkdir -p "$RUN_DIR"
    local existing_pid
    existing_pid="$(current_pid || true)"
    if pid_is_running "$existing_pid"; then
        log "lab: already running (pid $existing_pid) on ${LAB_HOST}:${LAB_PORT}"
        return 0
    fi
    rm -f "$PID_FILE"

    ensure_venv
    stage_fixture

    "$VENV_DIR/bin/snmpsim-command-responder" \
        "--data-dir=$SERVE_DIR" \
        "--cache-dir=$RUN_DIR/cache" \
        "--agent-udpv4-endpoint=${LAB_HOST}:${LAB_PORT}" \
        >"$LOG_FILE" 2>&1 &
    local pid=$!
    echo "$pid" >"$PID_FILE"

    if ! pid_is_running "$pid"; then
        log "lab: responder exited immediately; see $LOG_FILE"
        rm -f "$PID_FILE"
        return 1
    fi

    if ! wait_for_agent; then
        stop_pid "$pid"
        rm -f "$PID_FILE"
        return 1
    fi

    log "lab: up (pid $pid) on ${LAB_HOST}:${LAB_PORT}, fixture $FIXTURE_FILE"
}

cmd_down() {
    local pid
    pid="$(current_pid || true)"
    if ! pid_is_running "$pid"; then
        log "lab: not running"
        rm -f "$PID_FILE"
        return 0
    fi

    stop_pid "$pid"
    rm -f "$PID_FILE"
    log "lab: down"
}

cmd_status() {
    local pid
    pid="$(current_pid || true)"
    if pid_is_running "$pid"; then
        log "lab: running (pid $pid) on ${LAB_HOST}:${LAB_PORT}"
    else
        log "lab: not running"
    fi
}

main() {
    case "${1:-}" in
        up) cmd_up ;;
        down) cmd_down ;;
        status) cmd_status ;;
        *)
            log "usage: $0 {up|down|status}"
            return 2
            ;;
    esac
}

main "$@"
