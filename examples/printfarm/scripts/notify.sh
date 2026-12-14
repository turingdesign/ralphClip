#!/usr/bin/env bash
#---------------------------------------------------------------------#
# notify.sh — email the customer EXACTLY ONCE (R1).                    #
#                                                                      #
# This ticket depends on the print ticket, so it only runs after the    #
# print has been closed by the reconcile phase. The actuation guard      #
# (key "<ticket>:notify") ensures a requeue or crash-restart can't       #
# send a second email.                                                  #
#                                                                      #
# For email we MARK AFTER a successful send (unlike the printer), so a   #
# transient mailer failure simply retries — a duplicate email is mildly  #
# annoying, not physically dangerous, and the guard still prevents it    #
# once a send has succeeded.                                            #
#---------------------------------------------------------------------#
set -euo pipefail
GUARD="${RALPHCLIP_HOME:?RALPHCLIP_HOME not set}/scripts/lib/actuation-guard.sh"
TICKET="${RALPHCLIP_TICKET_ID:?RALPHCLIP_TICKET_ID not set}"
KEY="${TICKET}:notify"

if bash "$GUARD" check "$KEY"; then
    echo "Notification already sent for ${TICKET} — not repeating."
    echo "<promise>COMPLETE</promise>"
    exit 0
fi

# Phrase the message from the print job's outcome. The cleanest wiring is
# to read the depends-target (print) ticket's `outcome` field; for the
# example we read this ticket's own outcome and default to success.
#### INTEGRATION SEAM — resolve the print ticket + read its outcome #####
OUTCOME="success"
#######################################################################

#### INTEGRATION SEAM — replace with your real mailer ##################
echo "[notify] (stub) emailing customer: job ${TICKET} -> ${OUTCOME}"
#######################################################################

# Record only after the send above has succeeded (set -e guarantees we
# do not reach this line if the mailer command failed).
bash "$GUARD" mark "$KEY" "customer notified: ${OUTCOME}"
echo "<promise>COMPLETE</promise>"
