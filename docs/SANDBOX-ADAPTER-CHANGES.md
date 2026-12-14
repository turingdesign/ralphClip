# adapters.rex — sandbox layer changes (APPLIED)

> **Status: applied.** The changes described here have been merged into
> `adapters.rex` on top of the 2.2.1 code (`withTimeout` and the R3 in-flight
> check are preserved). This document is the record of what changed.
> **Validation caveat:** the merged ooRexx has been verified by structural
> reading, not executed — smoke-test with `--dry-run` and a throwaway ticket
> before trusting it on a real company.

## New methods (pure additions)

- `runGrok` — xAI Grok Build CLI (agentic), via the sandbox. Runtime names
  `grok` and `grok-build`.
- `runGrokApi` — xAI HTTP API (text-only), via the sandbox. Runtime name
  `grok-api`.
- `dispatchSandboxed` — routes an LLM run through `sandbox/sandbox-run.sh`
  using the shared `runCliCommand` template.
- `sandboxInvocation` — builds the launcher command line. The launcher path
  resolves as: `$RALPHCLIP_SANDBOX_BIN` if set, else
  `$RALPHCLIP_HOME/sandbox/sandbox-run.sh` (orchestrate.rex exports
  `RALPHCLIP_HOME`), else `sandbox/sandbox-run.sh` relative to the cwd.
  A missing launcher fails the dispatch — never a silent un-sandboxed run.
- `defaultProfile` — runtime → profile (gemini→research, trinity→strict,
  grok-api→strict, everything else→standard).
- `providerEnvVar` — runtime → API-key env var (claude→ANTHROPIC_API_KEY,
  mistral→MISTRAL_API_KEY, gemini→GEMINI_API_KEY, trinity→OPENROUTER_API_KEY,
  grok/grok-api→XAI_API_KEY).

Plus three attributes with setters: `agentName`, `sandboxProfile`,
`sandboxImage` (initialised to `''` in `init`; all shell-sanitised).

## Changed methods

- `run` dispatcher — three new cases: `grok`, `grok-build` → `runGrok`;
  `grok-api` → `runGrokApi`.
- `runClaude` / `runMistral` / `runGemini` — now set the `RC_*` env knobs
  (`RC_MODEL`, `RC_SKIP_PERMS`, `RC_MAX_TURNS`, `RC_MAX_PRICE`) and route
  through `dispatchSandboxed(...)` instead of invoking the CLI on the host.
- `runTrinity` — the curl call now happens **inside** the container
  (agent-entry `trinity` case). The OpenRouter key no longer appears on the
  host command line or in a host `.hdr` temp file. JSON parsing and cost
  logic are unchanged.

## Timeout ownership (decided)

The launcher's per-profile `timeout` (900/600/1200s) is the real kill switch.
`withTimeout` is retained as an **outer 1800s backstop** on every sandboxed
dispatch — it exceeds every profile timeout, so it only fires if the podman
client itself hangs. Policy lives in one place (`sandbox-run.sh`); the
backstop is a constant, not a second policy.

## Deliberately NOT sandboxed

`runScript`, `runRexx` (and `runMcpBridge`) are unchanged: deterministic
non-LLM runtimes run on the host by design.

## Cost caveats (unchanged from the original proposal)

- `runGrok` estimates cost from output volume (no machine-readable cost line).
- `runGrokApi` uses hardcoded estimates (~$3/$15 per 1M in/out; lower for
  `-fast`/`mini` variants) — **verify against current xAI pricing** and adjust
  the constants and `[cost_per_million_tokens.grok]` in your company.toml.
