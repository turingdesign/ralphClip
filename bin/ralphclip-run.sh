#!/usr/bin/env bash
#---------------------------------------------------------------------#
# ralphclip-run.sh — single-writer wrapper for the orchestrator         #
#                                                                      #
# R2 (cross-process half). Two overlapping orchestrate.rex runs share  #
# no lock — the in-process FossilMutex only serialises threads WITHIN  #
# one run. Without this wrapper, an overrunning cron job starting a    #
# second run can double-claim a ticket (TOCTOU between ticketNext and  #
# ticketChange) and double-dispatch into the printer.                  #
#                                                                      #
# This takes a non-blocking exclusive lock: if a run is already in     #
# progress, the new invocation exits 0 immediately rather than         #
# running concurrently. Use it everywhere you would have called        #
# orchestrate.rex directly — especially in cron.                       #
#                                                                      #
# Usage (from the company workspace dir):                              #
#   /path/to/ralphClip/bin/ralphclip-run.sh [orchestrate args...]      #
#                                                                      #
# Cron example (every 5 min, never overlapping):                       #
#   */5 * * * * cd ~/my-company/workspace && \                         #
#       ~/ralphclip/bin/ralphclip-run.sh >> runs/cron.log 2>&1         #
#---------------------------------------------------------------------#
set -euo pipefail

# Resolve ralphClip home (the dir above bin/) so we can find orchestrate.rex
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RALPHCLIP_HOME="$(dirname "$SCRIPT_DIR")"

# Lock file is per-workspace (keyed on the current dir) so different
# companies on one host don't block each other.
WORKSPACE="$(pwd)"
LOCK_DIR="${XDG_RUNTIME_DIR:-/tmp}"
LOCK_FILE="${LOCK_DIR}/ralphclip-$(printf '%s' "$WORKSPACE" | tr -c 'A-Za-z0-9' '_').lock"

if ! command -v flock >/dev/null 2>&1; then
    echo "[ralphclip-run] WARNING: flock not found; running WITHOUT a cross-run lock." >&2
    exec rexx "${RALPHCLIP_HOME}/orchestrate.rex" "$@"
fi

# -n: fail immediately (don't queue) if another run holds the lock.
# -E 200: distinct exit code for lock contention so it cannot be confused
#         with orchestrate.rex itself exiting non-zero.
# NOTE: no `exec` here — exec replaces this shell, so any || recovery
# block after it can never run; the contended case would exit 1 silently.
rc=0
flock -n -E 200 "$LOCK_FILE" rexx "${RALPHCLIP_HOME}/orchestrate.rex" "$@" || rc=$?
if [ "$rc" -eq 200 ]; then
    echo "[ralphclip-run] Another run holds the lock; skipping this invocation."
    exit 0
fi
exit "$rc"
