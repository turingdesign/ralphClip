#!/usr/bin/env bash
#---------------------------------------------------------------------#
# reconcile-print.sh — confirm a print's ACTUAL state (R3).            #
#                                                                      #
# The orchestrator's reconcile phase runs this for each in-flight       #
# ticket. It MUST print exactly one verdict line:                       #
#   RECONCILE: DONE      print finished successfully                    #
#   RECONCILE: FAILED    print errored / was cancelled                  #
#   RECONCILE: PENDING   still printing / state unknown (stay in-flight) #
#                                                                      #
# This is LEVEL-triggered: it reports the state NOW by querying the     #
# printer directly. That is what recovers the two broken cases — a      #
# crash during the print and a dropped MQTT 'finished' event — because  #
# we never depend on having observed a transition.                     #
#---------------------------------------------------------------------#
set -euo pipefail
TICKET="${RALPHCLIP_TICKET_ID:?RALPHCLIP_TICKET_ID not set}"
PRINTER_ID="bambu-01"

query_printer_state() {
    #### INTEGRATION SEAM — replace with a real status query ############
    # Must echo ONE token: PRINTING | FINISH | FAILED | UNREACHABLE
    # e.g. read the Bambu report topic once and extract gcode_state:
    #   mosquitto_sub -C 1 -W 5 -t "device/${PRINTER_ID}/report" ... \
    #     | jq -r '.print.gcode_state'
    echo "PRINTING"   # stub default — safe: keeps the ticket in-flight
    ###################################################################
}

state="$(query_printer_state || echo UNREACHABLE)"
echo "[reconcile] ${TICKET} on ${PRINTER_ID} reports: ${state}"

case "$state" in
    FINISH|FINISHED|DONE|IDLE_AFTER_PRINT)
        echo "RECONCILE: DONE" ;;
    FAILED|ERROR|CANCELLED)
        echo "RECONCILE: FAILED" ;;
    *)
        # PRINTING / UNREACHABLE / anything unknown -> not terminal yet.
        # If it stays here past max_runtime_seconds, the watchdog escalates.
        echo "RECONCILE: PENDING" ;;
esac
