#!/usr/bin/env bash
#---------------------------------------------------------------------#
# migrate-2.2.0.sh — schema migration for durable orchestration         #
#                                                                      #
# Adds the ticket columns introduced in 2.2.0 (R2/R3/R5) to an         #
# EXISTING company. New installs get these from setup.sh automatically. #
#                                                                      #
# Run this ONCE from inside the company workspace (the dir that holds  #
# company.toml and the Fossil checkout), with no orchestrator run in   #
# progress. It is idempotent: re-running it on an already-migrated     #
# company is harmless ("Field exists").                                #
#                                                                      #
#   cd ~/my-company/workspace                                          #
#   ~/ralphclip/migrate-2.2.0.sh                                       #
#                                                                      #
# New columns:                                                         #
#   resource       exclusive resource a ticket holds (e.g. "printer")  #
#   expected_by    watchdog deadline for in-flight tickets (epoch s)   #
#   outcome        terminal outcome of an actuated job (success/failure)#
#   part_revision  provenance: which revision was actuated             #
#   profile        provenance: which profile/recipe was used           #
#   printer_id     provenance: which device serviced the job           #
#---------------------------------------------------------------------#
set -euo pipefail

echo "ralphClip 2.2.0 schema migration"
echo "================================"

# Prefer fossil sql (operates on the open checkout); fall back to sqlite3.
FOSSIL_SQL="fossil sql"
if ! $FOSSIL_SQL "SELECT 1;" >/dev/null 2>&1; then
    if [ -f ../company.fossil ]; then
        FOSSIL_SQL="sqlite3 ../company.fossil"
    elif [ -f company.fossil ]; then
        FOSSIL_SQL="sqlite3 company.fossil"
    else
        echo "ERROR: not inside a Fossil checkout and no company.fossil found." >&2
        echo "Run this from the company workspace directory." >&2
        exit 1
    fi
fi

echo "Using: $FOSSIL_SQL"
echo ""
echo "Backing up before migration is STRONGLY recommended:"
echo "  fossil sqlite3 .. or copy ../company.fossil aside first."
echo ""

for col in \
    "resource TEXT DEFAULT ''" \
    "expected_by TEXT DEFAULT ''" \
    "outcome TEXT DEFAULT ''" \
    "part_revision TEXT DEFAULT ''" \
    "profile TEXT DEFAULT ''" \
    "printer_id TEXT DEFAULT ''"; do
    colname=$(echo "$col" | awk '{print $1}')
    if $FOSSIL_SQL "ALTER TABLE ticket ADD COLUMN $col;" 2>/dev/null; then
        echo "  Added field: $colname"
    else
        echo "  Field exists: $colname"
    fi
done

echo ""
echo "Migration complete. Verify with:"
echo "  $FOSSIL_SQL \"PRAGMA table_info(ticket);\""
