# Changelog — 2.2.0 (durable orchestration)

Makes ralphClip safe to coordinate interdependent subtasks with
**irreversible** terminal effects (start-print, send-email, place-order)
under retries, crashes, and dropped status channels. Implements R1–R6
from the orchestration validation report.

**Not yet runtime-verified** — authored without an ooRexx interpreter
available, so the REXX has not been executed. Shell scripts pass
`bash -n`; REXX passes structural balance checks. Take through the
shadow → gated → trusted rollout in `docs/DURABLE-ORCHESTRATION.md`
before actuating real hardware.

## Added

- **`lib/actuation.rex`** — `ActuationLedger` (R1). Idempotency keyed by
  logical `<ticketId>:<step>`; committed on-disk markers under
  `$RALPHCLIP_LEDGER`.
- **`scripts/lib/actuation-guard.sh`** — bash `check`/`mark` mirror of the
  ledger so script actuators share it with the orchestrator.
- **`bin/ralphclip-run.sh`** — `flock` wrapper (R2 cross-run). Launch the
  orchestrator through this, especially from cron.
- **`migrate-2.2.0.sh`** — adds the new ticket columns to an existing
  company (idempotent).
- **`examples/printfarm/`** — end-to-end worked example (single printer)
  exercising R1–R6, with clearly marked integration seams.
- **`docs/DURABLE-ORCHESTRATION.md`** — design + rollout.

## Changed

- **`lib/mutex.rex`** — `claimTicket(agentName, projCode, resource)`.
  Resource-aware: refuses to claim while the resource is held; stamps
  `resource=` at claim. Atomic within the existing `GUARDED` method.
- **`lib/fossil.rex`** — new class methods `resourceHeldBy` (in-progress /
  in-flight / **escalated** count as holding), `ticketsInStatus`,
  `epochNow`.
- **`adapters.rex`** — detects `<promise>IN_FLIGHT</promise>` →
  `result['inflight']`; `makeResult` defaults it to 0.
- **`lib/worker.rex`** — Ralph loop breaks on the in-flight signal; new
  in-flight outcome branch commits a `[dispatched]` checkpoint and returns
  `completed=.false, inflight=.true` (no close).
- **`orchestrate.rex`**
  - loads `lib/actuation.rex`; creates/exports `RALPHCLIP_LEDGER` and
    `RALPHCLIP_HOME`;
  - **startup sweep** (R4) recovers orphaned `in-progress` tickets using
    the ledger to decide reopen-vs-in-flight;
  - **reconcile phase** (R3) advances `in-flight` tickets via each
    dispatching agent's `reconcile_script`; applies the `expected_by`
    watchdog (escalate, keep resource held);
  - wave-commit gains an **in-flight branch**: sets `status=in-flight` +
    `expected_by`, keeps the resource, skips gates/close;
  - passes `resource` to `claimTicket`; carries `max_runtime_seconds`;
  - **provenance** (R5): `applyProvenance` stamps whitelisted fields from
    `RALPHCLIP_PROVENANCE:` lines on both the in-flight and completed
    paths.
- **`setup.sh`** — new ticket columns: `resource`, `expected_by`,
  `outcome`, `part_revision`, `profile`, `printer_id`.
- **`docs/CONFIG-REFERENCE.md`** — documents the new agent fields,
  promises, provenance convention, and ticket fields.

## New configuration

Agent TOML: `resource`, `reconcile_script`, `max_runtime_seconds`.
Actuator stdout: `<promise>IN_FLIGHT</promise>`,
`RALPHCLIP_PROVENANCE: key=value`. Reconcile stdout:
`RECONCILE: DONE|FAILED|PENDING`.

## Migration

Existing companies: run `migrate-2.2.0.sh` once from the workspace.
New companies: nothing to do (setup.sh includes the columns).
No change is required for companies that perform no irreversible actions —
all new fields default empty and the new phases are no-ops when there are
no in-flight or orphaned tickets.
