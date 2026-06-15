#!/usr/bin/env bash
#---------------------------------------------------------------------#
# dispatch-print.sh — START A PHYSICAL PRINT. *** IRREVERSIBLE ***      #
#                                                                      #
# R1: guarded by the actuation ledger so a retry, a requeue, or a       #
#     crash-restart can never start the same print twice.              #
# R3: emits IN_FLIGHT (not COMPLETE). The print is now running in the   #
#     world; the orchestrator parks the ticket in the durable           #
#     in-flight state and the reconcile phase confirms completion.      #
# R5: emits provenance (printer_id) for the orchestrator to stamp.      #
#---------------------------------------------------------------------#
set -euo pipefail

GUARD="${RALPHCLIP_HOME:?RALPHCLIP_HOME not set}/scripts/lib/actuation-guard.sh"
TICKET="${RALPHCLIP_TICKET_ID:?RALPHCLIP_TICKET_ID not set}"
KEY="${TICKET}:dispatch"
PRINTER_ID="bambu-01"
GCODE="out/${TICKET}.gcode"

# Provenance: which device is servicing this job (stamped on the ticket).
echo "RALPHCLIP_PROVENANCE: printer_id=${PRINTER_ID}"

# If we have ALREADY attempted this actuation, never send again. Hand
# straight back to the reconcile phase, which is the source of truth for
# the actual outcome.
if bash "$GUARD" check "$KEY"; then
    echo "Print already dispatched for ${TICKET} (ledger hit) — not repeating."
    echo "<promise>IN_FLIGHT</promise>"
    exit 0
fi

# ---------------------------------------------------------------------
# ORDERING NOTE (important, deliberate):
# We MARK the ledger BEFORE the irreversible send. The key means
# "actuation has been ATTEMPTED; never begin it again." This makes a
# double-print physically impossible. The cost: if the send then fails,
# reconcile will report FAILED and a human must re-trigger (with a fresh
# ticket). That bias — never double-fire, escalate on uncertainty — is
# the right default for irreversible physical actions.
#
# If instead you prefer transient send-failures to auto-retry (accepting
# a small double-print window on a crash between send and mark), move the
# `"$GUARD" mark` line to AFTER the send block. Choose with eyes open.
# ---------------------------------------------------------------------
bash "$GUARD" mark "$KEY" "print-start attempted on ${PRINTER_ID}"

#### INTEGRATION SEAM — replace with your real printer start command ####
# e.g. upload gcode over FTPS, then publish the MQTT 'start' to the Bambu:
#   curl -T "$GCODE" "ftps://${PRINTER_ID}/cache/job.gcode"
#   mosquitto_pub -t "device/${PRINTER_ID}/request" -m '{"print":{"command":"start"...}}'
echo "[dispatch] (stub) would upload ${GCODE} and start print on ${PRINTER_ID}"
#########################################################################

echo "Print start sent to ${PRINTER_ID} for ${TICKET}."
echo "<promise>IN_FLIGHT</promise>"
