#!/bin/bash
# {{CODE}} reconcile — SCAFFOLD STUB (created by charter-intake.rex).
# Called by the orchestrator's reconcile phase to learn the REAL state of
# an in-flight action. Must print exactly one of:
#   RECONCILE: DONE | FAILED | PENDING
# Until wired, PENDING is the only honest answer — the watchdog
# (max_runtime_seconds) will escalate to a human rather than guess.
echo "[{{CODE}}-reconcile] NOT CONFIGURED: cannot determine device state." >&2
echo "RECONCILE: PENDING"
