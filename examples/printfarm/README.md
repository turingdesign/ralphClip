# PrintFarm — durable orchestration of an irreversible side-effect

This example is the smallest thing that exercises every part of the 2.2.0
durability work (R1–R6): a single 3D printer fulfilling orders, where
**starting a print is irreversible**. The pipeline is a four-ticket chain:

```
resolve ──▶ slice ──▶ print (resource=printer) ──▶ notify
(R6)        (file)     (R1+R2+R3+R5)               (R1)
```

## What each step shows

- **resolve** (`resolver.toml` / `resolve-part.rex`) — a deterministic,
  non-AI agent (**R6**). Same order in, same `part_revision` + `profile`
  out, no model, no cost. It emits provenance the orchestrator stamps.
- **slice** (`slicer.toml` / `slice.sh`) — reversible (writes gcode), so
  no guard.
- **print** (`printer-dispatch.toml` / `dispatch-print.sh`) — the
  irreversible actuator:
  - **R1** idempotency: guarded by the actuation ledger, keyed
    `<ticket>:dispatch`. A retry/requeue/crash cannot start it twice.
  - **R2** resource lock: `resource = "printer"`. The orchestrator won't
    claim a second print ticket while one is active (and the `flock`
    wrapper stops two runs racing).
  - **R3** in-flight + reconcile: emits `<promise>IN_FLIGHT</promise>`
    instead of `COMPLETE`; the orchestrator parks the ticket as
    `in-flight` with a watchdog deadline; `reconcile-print.sh` later
    reports the printer's actual state.
  - **R5** provenance: emits `printer_id` (and the resolver emitted the
    revision/profile) for an auditable record of what was actuated.
- **notify** (`notify.toml` / `notify.sh`) — exactly-once email (**R1**,
  key `<ticket>:notify`), depends on the print ticket so it only fires
  after the print closes.

## Try it

```bash
# 1. Point a workspace at this example's agents/scripts/company.toml,
#    run setup.sh (new) or migrate-2.2.0.sh (existing) to get the new
#    ticket columns, then:
./seed.sh 1234

# 2. Advance the pipeline (always via the flock wrapper):
$RALPHCLIP_HOME/bin/ralphclip-run.sh
```

The print step will go **in-flight** and stay there (the stub
`query_printer_state` returns `PRINTING`). Each subsequent run re-checks
via the reconcile phase. Flip the stub to `FINISH` to watch reconcile
close the print and release the printer, which then lets `notify` fire.

## The two failure modes this fixes

1. **Crash mid-print.** The ticket is `in-flight` with the dispatch
   ledger marked. On restart, the startup sweep + reconcile phase query
   the printer's *current* state rather than waiting for an event that
   already passed — no permanent stall, no re-print.
2. **Dropped status channel.** Reconcile is level-triggered: it asks
   "what is the state now?" every run, so a missed `finished` event is
   recovered on the next pass; if nothing resolves before the watchdog
   deadline, the ticket escalates to a human and the printer stays
   locked until they clear it.

## Integration seams (the parts you must fill in)

Search the scripts for `INTEGRATION SEAM`:

- `dispatch-print.sh` — your real upload + start command.
- `reconcile-print.sh` — your real printer status query (must echo
  `PRINTING` / `FINISH` / `FAILED` / `UNREACHABLE`).
- `slice.sh` — your slicer CLI.
- `notify.sh` — your mailer, and reading the print ticket's `outcome`.
- `seed.sh` — confirm how your Fossil version reports a new ticket id.

Read `docs/DURABLE-ORCHESTRATION.md` for the full design and the
shadow → gated → trusted rollout before this touches a real printer.
