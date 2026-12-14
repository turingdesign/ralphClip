# PR: Sandbox layer + Grok runtimes + batch intake + output search

Branch: `feature/sandbox-layer`

## What this adds

- **Podman sandbox** (`sandbox/`): per-dispatch rootless containers with scoped
  keys, egress allowlists (standard/strict/research/trusted profiles), read-only
  rootfs, dropped caps, resource caps, and a hard-timeout kill switch.
  `sandbox-run.sh` is the launcher; `setup-sandbox.sh` builds images + proxies;
  `verify-sandbox.sh` proves the isolation invariants.
- **Grok runtimes**: `grok`/`grok-build` (official Grok Build CLI, agentic) and
  `grok-api` (xAI HTTP API, text-only).
- **Batch intake** (`scripts/batch-loader.rex`): a drop file of job lines →
  one Fossil ticket each, governance-aware (respects `require_approval`).
- **Output records + search** (`scripts/output-recorder.rex`,
  `fossil-search-setup.sh`, `search-output.sh`): a versioned, Fossil-full-text-
  searchable artifact per run, complementing the unversioned `runs/`.
- **Version-control gate** (`scripts/ensure-git.sh`): fail-closed check that a
  work dir is a git repo before dispatch.
- **Docs**: `SANDBOX-ARCHITECTURE`, `SANDBOX-GAP-ANALYSIS`,
  `ADDING-SANDBOXED-AGENTS`, `BATCH-INTAKE`, `OUTPUT-AND-SEARCH`,
  `VERSION-CONTROL`, `SANDBOX-INTEGRATION`, `SANDBOX-ADAPTER-CHANGES`.

## Integration status: APPLIED

Unlike earlier revisions of this branch, the core integration is done in-tree:

- **`adapters.rex`** — sandbox dispatch and the Grok runtimes are merged onto
  the 2.2.1 code (`withTimeout` preserved as an 1800s outer backstop; the
  launcher's per-profile timeout is the kill switch). All LLM runtimes
  (claude, mistral, gemini, trinity, grok, grok-api) dispatch through
  `sandbox/sandbox-run.sh`. See `docs/SANDBOX-ADAPTER-CHANGES.md`.
- **`orchestrate.rex`** — `grok grok-build grok-api` added to `knownRuntimes`;
  `[sandbox]` overrides carried through candidate → taskSpec; `--preflight`
  now checks podman + image + key for sandboxed runtimes; gate adapters get
  an `agentName`.
- **`lib/worker.rex`** — the task adapter is wired with `agentName` (REQUIRED:
  resolves the scoped key) plus the per-agent `sandboxProfile`/`sandboxImage`
  overrides.
- **Non-LLM runtimes** (`script`/`bash`/`rexx`/`oorexx`) deliberately remain
  un-sandboxed on the host: they are deterministic and under version control.

## Remaining TODOs (marked in-file)

1. `company.toml`: set `[cost_per_million_tokens.grok]` from current xAI
   pricing (see `docs/CONFIG-REFERENCE.md`); the `runGrokApi` cost constants
   carry the same caveat.
2. Runtime installs inside images: Mistral Vibe (`Containerfile.mistral`) and
   the Grok Build install line (`Containerfile.grok`) are marked TODO.
3. The Grok Build `--model` flag in `sandbox/images/agent-entry` is unverified.

## Relationship to the existing safety layer

`lib/safety.rex` (crash recovery) and `lib/actuation.rex` +
`scripts/lib/actuation-guard.sh` (exactly-once idempotency ledger) don't
confine an agent's privileges/filesystem/network, so this sandbox is
**complementary**, not a replacement — it adds the hard containment those
layers don't provide.

## Validation status (read before trusting)

- Bash scripts are `bash -n` clean; `ensure-git.sh` was executed end-to-end.
- **All ooRexx changes (adapters.rex, orchestrate.rex, lib/worker.rex,
  batch-loader.rex, output-recorder.rex) were verified by structural reading,
  not executed** (no ooRexx interpreter in the build environment).
  Before first real use: run `./sandbox/setup-sandbox.sh`, then
  `./sandbox/verify-sandbox.sh` (must be all-PASS), then
  `orchestrate.rex --preflight` and a `--dry-run` against a throwaway company.
