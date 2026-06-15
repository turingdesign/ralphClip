#!/usr/bin/env bash
#---------------------------------------------------------------------#
# seed.sh — create one demo order as a dependency chain of tickets.    #
#                                                                      #
#   resolve  ->  slice  ->  print (resource=printer)  ->  notify        #
#                                                                      #
# Each ticket `depends` on the previous, so the wave scheduler only     #
# releases a step when its predecessor has CLOSED. The print ticket is  #
# the only one that touches the printer; resource= is stamped on it at  #
# claim time by the orchestrator (not here).                           #
#                                                                      #
# Run from inside the company workspace (where company.fossil's         #
# checkout lives), after setup.sh / migrate-2.2.0.sh.                   #
#                                                                      #
# NOTE: capturing a new ticket's id from `fossil ticket add` varies by  #
# Fossil version. The helper below greps a 40-hex id from the command   #
# output; if your Fossil prints it differently, adjust new_ticket().    #
#---------------------------------------------------------------------#
set -euo pipefail

ORDER="${1:-1234}"
PROJECT="prints"

new_ticket() {
    # $1 = title, $2.. = extra "field=value" pairs (split into the space-
    # separated FIELD VALUE form that stock Fossil actually accepts)
    local title="$1"; shift
    local out id pair args=()
    for pair in "$@"; do
        args+=("${pair%%=*}" "${pair#*=}")
    done
    out="$(fossil ticket add title "$title" project "$PROJECT" status open type story "${args[@]}" 2>&1 || true)"
    id="$(printf '%s\n' "$out" | grep -oE '[0-9a-f]{40}' | head -1 || true)"
    if [ -z "$id" ]; then
        # Fallback: query the ticket table directly for this title.
        id="$(fossil sql ".mode list" "SELECT tkt_uuid FROM ticket WHERE title='$title' ORDER BY tkt_ctime DESC LIMIT 1;" 2>/dev/null)"
    fi
    printf '%s' "$id"
}

echo "Seeding order ${ORDER}..."

t_resolve="$(new_ticket "Resolve part for order ${ORDER}" assignee=resolver)"
echo "  resolve: ${t_resolve}"

t_slice="$(new_ticket "Slice part for order ${ORDER}" assignee=slicer depends="${t_resolve}")"
echo "  slice:   ${t_slice}"

t_print="$(new_ticket "Print part for order ${ORDER}" assignee=printer-dispatch depends="${t_slice}")"
echo "  print:   ${t_print}"

t_notify="$(new_ticket "Notify customer for order ${ORDER}" assignee=notify depends="${t_print}")"
echo "  notify:  ${t_notify}"

echo ""
echo "Seeded. Run the orchestrator (via the flock wrapper) to advance it:"
echo "  \$RALPHCLIP_HOME/bin/ralphclip-run.sh"
