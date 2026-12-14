# Sandbox layer integration — status and setup

The core integration is **applied in this tree**. What used to be a list of
required hand-edits is now a record of what was wired where, plus the host
setup you still have to run once.

## What is already wired

| Where | What |
|-------|------|
| `adapters.rex` | All LLM runtimes (claude, mistral, gemini, trinity, grok, grok-api) dispatch through `sandbox/sandbox-run.sh`; Grok adapters added; `agentName`/`sandboxProfile`/`sandboxImage` attributes; `withTimeout` kept as an 1800s outer backstop. See `SANDBOX-ADAPTER-CHANGES.md`. |
| `orchestrate.rex` | `grok grok-build grok-api` in `knownRuntimes`; `sandbox.profile`/`sandbox.image` read from each agent TOML and carried through candidate → taskSpec; `--preflight` checks podman + runtime image + key (scoped file or env var) for every sandboxed runtime; quality-gate adapters get `agentName = gateName`. |
| `lib/worker.rex` | Task adapter wired: `agentName` (**required** — resolves `~/.ralphclip/secrets/<name>.env` and names the container; sandboxed dispatch fails closed without it) plus the per-agent overrides. |
| Non-LLM runtimes | `script`/`bash`/`rexx`/`oorexx` deliberately stay un-sandboxed on the host — deterministic, version-controlled, no third-party model in the loop. |

## 0. Host setup (once)

```bash
cd sandbox
./setup-sandbox.sh                  # build images, create egress networks + proxies
./verify-sandbox.sh                 # MUST be all-PASS before you trust it
cd ..
./scripts/fossil-search-setup.sh    # (optional) enable Fossil full-text search
```

Then a scoped key per agent (falls back to the provider env var if absent):

```bash
cp sandbox/secrets/researcher.env.example ~/.ralphclip/secrets/researcher.env
chmod 600 ~/.ralphclip/secrets/researcher.env   # edit in the real key
```

**Fallback runtimes share the agent name.** If an agent's TOML sets
`fallback_runtime`, the same `<agent>.env` is used for the fallback dispatch —
so include the fallback provider's key in that file too, or fallback attempts
will fail inside the container and burn retries.

## 1. Optional hooks (not applied — copy in if wanted)

### 1a. Version-control gate (fail-closed) — before dispatch

```rexx
ADDRESS SYSTEM 'bash "' || ralphclipHome || '/scripts/ensure-git.sh" "' || agentWorkDir || '"'
IF RC \= 0 THEN DO
  CALL logGov 'BLOCKED', projCode, agentName '→ working dir not under version control'
  mutex~ticketChange(ticketId, 'status=open')
  ITERATE
END
```

### 1b. Versioned, searchable run record — after a dispatch returns

```rexx
::REQUIRES 'scripts/output-recorder.rex'      /* at top of file */
...
CALL recordRunOutput lastResult, ticketId, agentName, projCode, -
                     taskSpec['agentRuntime'], taskSpec['agentModel'], -
                     'standard', '', 0
```

This is optional and partly overlaps native capture: RalphClip already writes
`runs/`, `traces/`, `handoffs/`, `parked_tasks/`, and the `AgentLearnings`
wiki. The recorder adds a *committed, full-text-searchable* per-run artifact
under `artifacts/`, which the unversioned `runs/` is not.

## 2. `company.toml` — cost table for Grok

The tracer prices runs from `[cost_per_million_tokens.<runtime>]`. Add Grok —
**set the rates from current xAI pricing; do not trust stale numbers**:

```toml
[cost_per_million_tokens.grok]
input  = 0.00     # TODO: current xAI pricing
output = 0.00     # TODO: current xAI pricing

[cost_per_million_tokens.grok-api]
input  = 0.00     # TODO: current xAI pricing
output = 0.00     # TODO: current xAI pricing
```

## 3. Schema notes (reconciled)

- Agent TOMLs use the real **flat** schema (agent name = filename; scope via
  `allowed_paths`/`forbidden_paths`). The `[sandbox]` table is optional and
  flattens to `sandbox.profile` / `sandbox.image`.
- The batch loader writes the real custom ticket columns (`project`,
  `assignee`, `gate_type`, `depends`, `goal_id`, `goal_chain`, `acceptance`).
- The output-recorder reads the documented adapter result fields exactly as
  in `CONFIG-REFERENCE.md`.

## Before first real use

The ooRexx changes were verified by structural reading, **not executed**.
Run, in order: `sandbox/verify-sandbox.sh` (all-PASS), `orchestrate.rex
--preflight`, then a `--dry-run` against a throwaway company.
