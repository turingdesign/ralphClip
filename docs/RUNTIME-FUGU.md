# Runtime: Sakana Fugu (`fugu`)

Sakana Fugu is a **learned multi-agent orchestration system delivered as one
model**: a coordinator LLM that decomposes a request, routes sub-tasks across
a pool of frontier models, verifies their work, and returns a single answer
through one OpenAI-compatible API. RalphClip integrates it as a **text-only
HTTP runtime** in the same lane as `grok-api` — no file edits, no local CLI;
curl + jq inside the sandbox container do the call.

## Verified API facts (June 2026 — re-verify before production)

| Item | Value |
|------|-------|
| Base URL | `https://api.sakana.ai/v1` (chat completions: `/v1/chat/completions`) |
| Auth | `Authorization: Bearer $SAKANA_API_KEY` |
| Key env var | `SAKANA_API_KEY` (keys created at console.sakana.ai; shown once) |
| Models | `fugu` (default, latency-balanced) · `fugu-ultra` (deep multi-step; dated alias `fugu-ultra-20260615`) |
| Wire format | OpenAI-compatible (Chat Completions and Responses endpoints) |
| Reasoning effort | `high` / `xhigh` accepted via `reasoning.effort` — **not wired here**; the exact chat-completions parameter shape was not verified, so agent-entry omits it (TODO) |

## How it's wired in RalphClip

- Runtime names: `fugu` (canonical) or `sakana` (alias) in an agent TOML.
- Adapter: `runFugu` in `adapters.rex` — same parse path as Trinity/grok-api
  (extracts `content`, `prompt_tokens`, `completion_tokens` from the raw JSON).
- Container: `ralphclip-agent:fugu` (base image only; curl+jq). Built by
  `sandbox/setup-sandbox.sh`.
- Default egress profile: **`strict`** (model endpoints only);
  `(^|\.)sakana\.ai$` is in both `strict.allow` and `standard.allow`.
- Key: scoped `~/.ralphclip/secrets/<agent>.env`, else host `SAKANA_API_KEY`.
- Timeout: profile kill switch (strict = 600s) + the 1800s adapter backstop.
  Fugu-ultra turns have been reported from ~11s up to ~4.5 minutes on heavy
  tasks — if ultra runs hit the 600s wall, give that agent
  `[sandbox] profile = "standard"` (900s) or `"research"` (1200s).

## Governance caveats — read these

**1. Cost undercount (orchestration tokens).** Fugu bills the tokens its
internal agents consume (delegation, cross-checks, synthesis) at standard
input/output rates, but reports them **outside** `usage.prompt_tokens` /
`completion_tokens`, in `token_details`. RalphClip's per-run cost — and
therefore the Budget wiki page, project caps, and per-agent caps — is computed
from the visible in/out counts only, so **tracked spend understates real
spend**. Early reports show orchestration usage can be several multiples of
the visible output on hard tasks, and it is largest on `fugu-ultra`.
Mitigations: keep `budget_usd` conservative; reconcile against the Sakana
console regularly; or use a subscription plan (Standard/Pro/Max) so overrun
risk is bounded by the tier rather than per-token drift.

**2. Pricing.** `fugu-ultra` launch pricing was $5 / $30 per 1M input/output
tokens at standard context (long-context requests are billed higher). The
adapter uses those constants for ultra and deliberately prices standard
`fugu` at **0** because a verified per-token rate wasn't available at
authoring time — set `[cost_per_million_tokens.fugu]` in `company.toml` once
confirmed, and re-check ultra's rates in the console.

**3. Regional availability.** Fugu is **not available in the EU/EEA, UK, or
Switzerland** at launch (GDPR work in progress, no published timeline).

**4. Determinism and auditability tension.** RalphClip's design values are
determinism, auditability, and tight governance. Fugu's value proposition is
the opposite trade: it routes your prompt across an opaque, non-fixed pool of
third-party models (OpenAI, Anthropic, Google among them) and does not expose
the routing plan. Concretely: the same dispatch may take different internal
paths on different runs; you cannot attribute an output to a specific
underlying model; and your prompt content transits providers you didn't
explicitly choose. Recommended posture:

- Use Fugu in **advisory lanes** — planning, decomposition, review, research
  synthesis — where its output becomes tickets or reports that deterministic
  gates and humans check before anything actuates.
- Keep it **off actuation paths** and out of agents with write scope
  (`allowed_paths = []` as in the example TOML).
- Treat prompts to Fugu as leaving your provider boundary: don't route
  tickets containing sensitive or client-restricted material to a `fugu`
  agent; the per-key **custom model pool** option on the Sakana console can
  exclude specific providers if you need a narrower pool.

## Example agent

See `sandbox/agents/planner-fugu.toml.example` and
`sandbox/secrets/planner-fugu.env.example`. Smoke test after setup:

```bash
echo 'How many r in the word strawberry? Then output <promise>COMPLETE</promise>.' > /dev/shm/t.prompt
mkdir -p /tmp/fuguspace
sandbox/sandbox-run.sh planner-fugu fugu ralphclip-agent:fugu /tmp/fuguspace /dev/shm/t.prompt strict
```

## Not implemented (deliberate)

An **agentic** Fugu lane (Fugu driving the Codex CLI inside a `standard`
container, editing `/work` like the `grok` runtime does) is feasible — Sakana
ships a one-line Codex install — but is not included: it would put an opaque
multi-model router directly on the file-editing path, which amplifies caveat 4.
If you want it later, it follows the `grok` runtime's pattern: a
`Containerfile.codex-fugu`, an agent-entry case, and a `standard`-profile
dispatch.
