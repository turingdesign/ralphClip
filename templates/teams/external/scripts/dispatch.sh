#!/bin/bash
# {{CODE}} external dispatch — SCAFFOLD STUB (created by charter-intake.rex).
#
# FAILS CLOSED ON PURPOSE. External actions are irreversible; a stub that
# pretended to succeed would corrupt your company state. Wire the real
# command, wrap it in the actuation guard for exactly-once semantics
# (see examples/printfarm/scripts/dispatch-print.sh for the full pattern):
#
#   GUARD="$RALPHCLIP_HOME/scripts/lib/actuation-guard.sh"
#   bash "$GUARD" "{{CODE}}-dispatch-$RALPHCLIP_TICKET_ID" \
#        your-real-command --here || exit 1
#   echo "<promise>IN_FLIGHT</promise>"   # if completion arrives later
#   # or, for synchronous actions that finish immediately:
#   # echo "<promise>COMPLETE</promise>"
echo "[{{CODE}}-dispatch] NOT CONFIGURED: refusing to actuate." >&2
exit 1
