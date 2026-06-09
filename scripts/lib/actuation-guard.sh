#!/usr/bin/env bash
#---------------------------------------------------------------------#
# actuation-guard.sh — idempotency ledger for irreversible actuators   #
#                                                                      #
# R1. Mirrors lib/actuation.rex so bash actuators (dispatch-print,     #
# notify, ...) share ONE ledger with the orchestrator. The marker is   #
# a file per logical key under $RALPHCLIP_LEDGER (absolute path        #
# exported by orchestrate.rex; falls back to ./actuations).            #
#                                                                      #
# The key MUST be logical and attempt-independent:                     #
#     "<ticketId>:<step>"     e.g.  "ab12cd:dispatch" , "ab12cd:notify" #
# Never include an attempt number, or retries will re-fire.            #
#                                                                      #
# Usage:                                                               #
#   actuation-guard.sh check <key>          # exit 0 if already done    #
#   actuation-guard.sh mark  <key> [detail] # record as done            #
#                                                                      #
# Typical actuator pattern:                                            #
#   KEY="$RALPHCLIP_TICKET_ID:dispatch"                                #
#   if actuation-guard.sh check "$KEY"; then                           #
#       echo "already dispatched — not repeating"                      #
#   else                                                               #
#       do_the_irreversible_thing                                      #
#       actuation-guard.sh mark "$KEY" "print-start sent"              #
#   fi                                                                 #
#---------------------------------------------------------------------#
set -euo pipefail

LEDGER="${RALPHCLIP_LEDGER:-actuations}"
cmd="${1:-}"
key="${2:-}"

if [ -z "$cmd" ] || [ -z "$key" ]; then
    echo "usage: actuation-guard.sh check|mark <key> [detail]" >&2
    exit 2
fi

# Map ':' and '/' to '_' for a safe filename (matches the REXX side)
safekey="$(printf '%s' "$key" | tr ':/' '__')"
marker="${LEDGER}/${safekey}.done"

case "$cmd" in
    check)
        # exit 0 (success) when the marker exists => "already actuated"
        [ -f "$marker" ]
        ;;
    mark)
        mkdir -p "$LEDGER"
        {
            printf 'actuated: %s\n' "$key"
            printf 'at: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
            printf 'detail: %s\n' "${3:-}"
        } > "$marker"
        ;;
    *)
        echo "actuation-guard.sh: unknown command '$cmd'" >&2
        exit 2
        ;;
esac
