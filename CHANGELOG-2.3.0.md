# RalphClip 2.3.0 — Sandbox layer

## Headline

All LLM runtimes now dispatch inside a rootless Podman container, per
dispatch: read-only rootfs, dropped capabilities, scoped `/work` mount
(the agent's `working_dir`), per-profile egress through an allowlisting
proxy, scoped per-agent API keys, resource caps, and a hard-timeout kill
switch. Fail-closed: a missing image, network, proxy, or key aborts the
dispatch — nothing ever falls back to an un-sandboxed run.

Non-LLM runtimes (`script`/`bash`/`rexx`/`oorexx`) deliberately remain
un-sandboxed on the host: deterministic, version-controlled, no third-party
model in the loop.

## New

- `sandbox/` — launcher (`sandbox-run.sh`), image builds + egress networks +
  proxies (`setup-sandbox.sh`), isolation-invariant test suite
  (`verify-sandbox.sh`), Containerfiles, egress allowlists, example agent
  TOMLs and secret files.
- Egress profiles: `standard` (model APIs + registries + github),
  `strict` (model APIs only), `research` (open web, every CONNECT logged),
  `trusted` (no network).
- Grok runtimes: `grok`/`grok-build` (xAI Grok Build CLI, agentic) and
  `grok-api` (xAI HTTP API, text-only).
- `scripts/batch-loader.rex` — drop-file batch intake → governed tickets.
- `scripts/output-recorder.rex` + `fossil-search-setup.sh` +
  `search-output.sh` — versioned, full-text-searchable run artifacts.
- `scripts/ensure-git.sh` — fail-closed version-control gate (optional hook).
- Sakana Fugu runtime (`fugu`/`sakana`): OpenAI-compatible Sakana API lane
  alongside grok-api; strict profile default; `SAKANA_API_KEY`; image
  `ralphclip-agent:fugu`; docs/RUNTIME-FUGU.md covers the orchestration-token
  cost undercount, EU/EEA/UK/CH unavailability, and the determinism tension
  (advisory lanes only). Example agent: sandbox/agents/planner-fugu.
- docs/GETTING-STARTED.md — checkpointed setup path with verification tests
  and five graduated starter exercises.
- docs/PROJECT-GUIDE.md — project setup and the seven channels by which
  files/context reach agents.
- Charter intake (scripts/charter-intake.rex + templates/teams/ +
  docs/CHARTER-INTAKE.md): wiki-page charters (Intake/<code>) with attached
  files and typed goals -> validated plan -> human approval on the page
  (Intake/Dashboard as the approval dashboard) -> auto-provisioned project:
  working_dir + git, attachments to docs/, context/goal wiki pages,
  company.toml block, a fresh per-project team from type templates
  (coding/content/data/external), seed epics to the planner. External-type
  projects get no LLM planner and fail-closed operator stubs. Fossil wiki/
  attachment mechanics verified live on fossil 2.23; the ooRexx itself is
  read-verified only.
- zerostack runtimes: 'zerostack' (agentic Rust CLI via OpenRouter, standard
  profile, hash-pinned static v1.7.1 binary) and 'zerostack-local' — the
  first fully OFFLINE dispatch lane: new 'local' profile + egress-local
  --internal network + dual-homed rc-ollama (sandbox/setup-local-llm.sh);
  no key, no internet route, zero token cost. Binary contract (stdout
  purity, exit codes, retries, key fail-close, config/base_url mechanism,
  MCP disable) verified LIVE against the release binary; loop mode's
  no-self-termination semantics verified in source, hence one-shot -p is
  the dispatch primitive. verify-sandbox.sh gains local-lane tests.
- Docs: SANDBOX-ARCHITECTURE, SANDBOX-INTEGRATION, SANDBOX-ADAPTER-CHANGES,
  SANDBOX-GAP-ANALYSIS, ADDING-SANDBOXED-AGENTS, BATCH-INTAKE,
  OUTPUT-AND-SEARCH, VERSION-CONTROL.

## Changed

- `adapters.rex` — claude/mistral/gemini/trinity route through the sandbox;
  Grok adapters added; `agentName`/`sandboxProfile`/`sandboxImage`
  attributes; Trinity's key no longer touches the host command line;
  `withTimeout` retained as an 1800s outer backstop (the launcher's
  per-profile timeout is the kill switch); RC_MODEL always set to prevent
  cross-dispatch env leakage.
- `orchestrate.rex` — Grok runtimes in `knownRuntimes`; `[sandbox]`
  overrides carried candidate → taskSpec; `--preflight` now checks
  podman + runtime image + reachable key for sandboxed runtimes; gate
  adapters get an `agentName`.
- `lib/worker.rex` — task adapter wired with `agentName` (resolves the
  scoped key file) and the per-agent sandbox overrides.
- `docs/CONFIG-REFERENCE.md`, `README.md` — new runtimes, `[sandbox]`
  table, sandbox-aware preflight, Grok cost placeholders (set from current
  xAI pricing).

## Validation status

Shell is `bash -n` clean and the launcher/verify architecture mirrors the
tested design. **The ooRexx changes were verified by structural reading,
not executed.** Before first real use: `sandbox/setup-sandbox.sh` →
`sandbox/verify-sandbox.sh` (all-PASS required) → `orchestrate.rex
--preflight` → `--dry-run` on a throwaway company.

## Known TODOs (marked in-file)

- Mistral Vibe and Grok Build install lines in their Containerfiles.
- Grok Build `--model` flag in `sandbox/images/agent-entry` unverified.
- Grok cost rates (company.toml + runGrokApi constants) — set from current
  xAI pricing.

## Post-release fixes

Found by running the orchestrator end to end (stub container runtime) and
covered by `tests/test-regressions.sh`:

- **Security: agent output could run on the host.** Story titles parsed from
  an epic's output were interpolated into a shell command when looking up the
  new ticket. The lookup now goes through `FossilHelper~latestTicketId`
  (sanitised, direct ticket-table query).
- **Parked tickets were re-dispatched every run.** Parking left the ticket
  `in-progress`, so the startup sweep reopened it. Parked tickets now get
  status `parked` (`fail_action = "skip"` sets `skipped`); requeue with
  `rexx review.rex requeue <id>`.
- **Suspension and the review queue queried a command Fossil does not have**
  (`fossil ticket list <filters>`). Suspension now really escalates the
  agent's open tickets, and `review.rex list` / `approve` see escalated,
  awaiting-approval and parked tickets.
- **`story:` dependencies never resolved** (compound-variable tails used the
  value of `title`, not a field name). Dependent stories now carry the
  resolved ticket id.
- **Concurrent agents shared settings.** Model, key variable, skip-permissions
  and the `RALPHCLIP_*` script variables were set in the orchestrator's
  process environment, which every worker in a wave shares. They now travel
  on each dispatch's own command line.
- **Promise-only output was rejected as "suspiciously short".** An agentic
  runtime that prints just `<promise>COMPLETE</promise>` now completes.
- **Sandbox failures were all `transient: Unknown error`.** The dispatch's
  stderr is now captured per dispatch (still kept out of the parsed output):
  launcher fail-closed exits (90-98: podman, image, network, proxy, key) and
  CLI auth errors are `fatal` with the real message and are not retried, and
  the stderr, including the `sandbox-manifest` audit line, is written to the
  agent's run log.
- **`cron:` triggers were never evaluated**, so a `cron:` agent ran on every
  invocation. The expression is now matched against the run's start time.
- **A stopped egress proxy or `rc-ollama` passed the checks** (`podman
  container exists` is true for a stopped container). The launcher and
  `--preflight` now require it to be running; `--preflight` also checks the
  proxy for each agent's profile.
- **Fallback runtimes ran in the primary's image with the primary's key.** A
  fallback now uses its own runtime's default image and its own scoped key
  file `<agent>.<runtime>.env` (else the provider env var). The egress
  profile override is kept, except `local`.
- **Quality-gate failures reopened the ticket without limit.** After
  `[governance.escalation] max_gate_failures` (default 3) the ticket is
  escalated with an escalation document.
- **One failed runtime image build aborted `setup-sandbox.sh`** before the
  remaining images, networks and proxies. Runtime images now build
  independently and failures are listed at the end; `base` and the proxy
  image are still required.
- Tests set `USER` when it is missing (Fossil refuses to run without one).
