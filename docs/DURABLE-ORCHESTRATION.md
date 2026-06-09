# Durable Orchestration (v2.2)

This document describes the changes that let ralphClip durably coordinate
interdependent subtasks whose terminal effects are **irreversible** —
starting a 3D print, sending a customer email, placing an order — under
retries, crashes, and dropped status channels.

It is the implementation of remediations **R1–R6** from the orchestration
validation report. Read that report first for the failure analysis; this
document is the "what changed and why" companion.

> **Status: written, not yet runtime-verified.** The code matches the
> existing contracts line-for-line and passes structural checks, but
> ooRexx was not available in the authoring environment, so it has not
> been executed. Treat this as a reviewable change set to take through
> the shadow → gated → trusted rollout on a VM **before** it is allowed
> to actuate a real device. See "Rollout" below.

---

## The model in one picture

A job with an irreversible step now flows through an explicit, durable
state machine rather than blocking inside one worker:

```
 open ──claim(resource)──▶ in-progress ──dispatch fires──▶ in-flight ──reconcile──▶ closed
   ▲                            │  (IN_FLIGHT promise,         │ (DONE/FAILED)
   │                            │   ledger marked,             │
   └── startup sweep            │   expected_by set)           ├── PENDING + past deadline ──▶ escalated
       (orphan, not actuated)   │                              │      (resource stays held)
                                └── crash here ──▶ startup sweep sees ledger mark ──▶ in-flight
```

The resource (e.g. the printer) is held continuously from claim until the
ticket reaches a terminal state, so nothing else can actuate it in the
meantime.

---

## R1 — Idempotent actuation (the actuation ledger)

**Problem.** `TaskWorker~execute` re-invokes `adapter~run()` on retry, and
nothing recorded that the irreversible step had already happened — so a
retry, a requeue, or a crash-restart could fire it twice. Double-print.

**Fix.** A ledger keyed by a *logical, attempt-independent* key
`"<ticketId>:<step>"` (e.g. `ab12:dispatch`, `ab12:notify`). Before
acting, the actuator checks the ledger; the marker means "this
irreversible step has been **attempted**; never begin it again." The
reconcile phase — not the ledger — is the source of truth for the actual
*outcome*.

- `lib/actuation.rex` — `ActuationLedger` class (REXX side).
- `scripts/lib/actuation-guard.sh` — identical semantics for bash
  actuators (`check` / `mark`).
- Storage: one committed marker file per key under `$RALPHCLIP_LEDGER`
  (an absolute path the orchestrator exports; resolves to
  `<workspace>/actuations`). On disk ⇒ survives a crash on the same host;
  inside the Fossil checkout ⇒ the orchestrator's existing commits make
  it durable across machines.

**Ordering choice (documented in `dispatch-print.sh`).** The example marks
the ledger *before* the irreversible send, which makes a double-fire
physically impossible at the cost of requiring a human re-trigger if the
send then fails. Email (`notify.sh`) marks *after* a successful send,
since a duplicate email is harmless and transient failures should retry.
This is a per-actuator decision and is called out at the relevant line.

## R2 — Resource serialisation (no two jobs on one device)

**Problem.** The `FossilMutex` is `GUARDED` — it only serialises threads
*within one run*. Two overlapping runs (an overrunning cron) could both
`ticketNext` → `ticketChange` the same open ticket, or two different
tickets could both target the one printer.

**Fix, two layers:**

- **Cross-run:** `bin/ralphclip-run.sh` wraps the orchestrator in a
  non-blocking `flock`. A second invocation while one is running exits 0
  immediately. **Always launch through this wrapper** (especially in
  cron).
- **In-run:** an agent declares `resource = "printer"`. `claimTicket` is
  now resource-aware: inside the existing `GUARDED` method it refuses to
  claim if the resource is already held, and stamps `resource=` on the
  ticket at claim. "Held" = any ticket with that resource in
  `in-progress`, `in-flight`, **or** `escalated`. The `escalated` case is
  deliberate: if the watchdog lost contact with the device, we keep it
  locked until a human resolves it rather than dispatch onto a printer we
  can't see (`lib/fossil.rex` `resourceHeldBy`).

## R3 — Split dispatch from await (`in-flight` + reconcile phase)

**Problem.** The worker blocked on `~result` waiting for the whole job,
so a multi-hour print didn't fit the batch model (and would hit the 120s
script timeout), and a dropped completion event left the run hanging on
an edge that had already passed.

**Fix.** Dispatch and await are separated by a durable state:

1. The actuator dispatches and emits `<promise>IN_FLIGHT</promise>`
   instead of `COMPLETE`. `adapters.rex` surfaces this as
   `result['inflight']`; `worker.rex` returns an in-flight outcome;
   `orchestrate.rex` parks the ticket as `status=in-flight`, sets a
   watchdog deadline `expected_by = now + max_runtime_seconds`, keeps the
   resource held, and does **not** run gates or close.
2. A new **reconcile phase** runs near the top of every orchestrator
   invocation. For each in-flight ticket it runs the dispatching agent's
   `reconcile_script`, which reports the job's **actual current state**
   (`RECONCILE: DONE|FAILED|PENDING`). This is *level-triggered*: it asks
   "what is true now?" rather than waiting for a transition, which is what
   recovers a missed event. DONE/FAILED close the ticket (releasing the
   resource); PENDING past `expected_by` escalates to a human.

> **Design note / correction to the original R3 sketch.** The report
> floated a `trigger = "always"` reconcile *agent*. That cannot work:
> candidate discovery skips any agent with no open ticket
> (`IF peekTicket = '' THEN ITERATE`), so such an agent would never run.
> Reconciliation is therefore a built-in orchestrator **phase** keyed off
> the dispatching agent's `reconcile_script`, not an agent.

## R4 — Startup sweep (no silent stalls)

**Problem.** The string `in-progress` was *write-only* across the entire
codebase — set at claim, never read. A ticket whose worker died was
stranded forever.

**Fix.** At startup (holding the `flock`, so no run is active), any
`in-progress` ticket is an orphan. The sweep routes it **safely using the
R1 ledger**: if the dispatch step was already actuated, move it to
`in-flight` so reconcile confirms reality (never re-run); otherwise reopen
it for a clean attempt. R1 and R4 compose — the ledger is the source of
truth for "did the irreversible thing happen."

## R5 — Provenance

**Problem.** Per-job provenance (what revision/profile/device serviced a
job) was not captured, so the audit substrate couldn't answer "what did we
actually actuate?"

**Fix.** Actuators emit `RALPHCLIP_PROVENANCE: key=value` lines; the
orchestrator parses a whitelist (`part_revision`, `profile`, `printer_id`,
`outcome`) and stamps them on the ticket. Fossil writes stay in the
orchestrator (mutex-routed); actuators stay side-effect-only. Values must
be single tokens.

## R6 — Deterministic resolver

**Problem.** Friction/nondeterminism at the step that chooses what to
actuate.

**Fix.** Model that step as a non-AI `runtime = "rexx"` agent (see
`examples/printfarm/scripts/resolve-part.rex`): same input ⇒ same
`part_revision`/`profile`, no model call, no cost. ralphClip already
treats non-AI agents as first-class, so this is configuration, not new
machinery.

---

## Files changed

| File | Change |
|------|--------|
| `lib/actuation.rex` (new) | R1 ledger class |
| `scripts/lib/actuation-guard.sh` (new) | R1 bash guard |
| `bin/ralphclip-run.sh` (new) | R2 flock wrapper |
| `lib/mutex.rex` | R2 resource-aware `claimTicket` |
| `lib/fossil.rex` | `resourceHeldBy`, `ticketsInStatus`, `epochNow` |
| `adapters.rex` | R3 `IN_FLIGHT` detection |
| `lib/worker.rex` | R3 in-flight outcome branch |
| `orchestrate.rex` | ledger/home env, R4 sweep, R3 reconcile phase, in-flight commit branch, R5 provenance, resource-aware claim |
| `setup.sh` | new ticket columns |
| `migrate-2.2.0.sh` (new) | columns for existing companies |
| `examples/printfarm/**` (new) | end-to-end worked example |
| `docs/CONFIG-REFERENCE.md` | new fields |

## Rollout (do not skip)

1. **Review** the patch. Nothing here has executed.
2. **Migrate a test company** (`migrate-2.2.0.sh`) and run the
   `examples/printfarm` flow with the **stub** dispatch/reconcile scripts
   (no real printer). Confirm: a job goes in-flight, survives a simulated
   crash (kill the run mid-flight, restart — the sweep + reconcile should
   recover it without re-dispatching), and the watchdog escalates when you
   leave reconcile returning PENDING past a short `max_runtime_seconds`.
3. **Shadow phase:** wire the real `reconcile_script` (read-only printer
   query) but keep `dispatch-print.sh` a no-op log. Verify reconcile reads
   true state.
4. **Gated phase:** enable real dispatch but keep `dispatch-print` in
   `require_approval`, so a human releases each print.
5. **Trusted phase:** remove the approval gate only once you have watched
   the crash/restart and double-dispatch tests pass repeatedly.
