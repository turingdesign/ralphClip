# RalphClip — Safeguard Gap Analysis

**Context:** Assessment of [RalphClip](https://github.com/turingdesign/ralphClip) as the orchestration layer for a multi-agent, one-person company, measured against the money / risk / reputation / error safeguards defined for that setting.
**Date:** 2026-06-16

---

## How to read this

| Rating | Meaning |
|--------|---------|
| ✅ Covered | RalphClip implements this well enough to rely on as-is |
| 🟡 Partial | The mechanism exists but enforcement is soft, coarse, or easy to bypass |
| ❌ Missing | No equivalent control; would need to be built around RalphClip |

**The one framing to keep in mind:** RalphClip's controls are overwhelmingly *detect-and-revert* or *ledger-based*, not *prevent-and-enforce at the rails*. Budgets are an accounting ledger, not a payment-rail stop. Scope is an after-the-fact revert, not a sandbox. The audit log is append-only by convention, not by permission. For a solo dev shop on a trusted local machine producing code, that trade-off is reasonable. It stops being reasonable wherever real money movement, customer data, or public comms at scale are involved.

**Scope note on "money":** the spend RalphClip governs is *model / compute cost*, not *business funds* (vendor payments, ad spend, payouts, refunds). Most of the money column below is therefore "missing" not because RalphClip is weak, but because it was never in that business.

---

## Foundation — the four pillars

| Pillar | Rating | RalphClip today | Recommended add-on |
|--------|--------|-----------------|--------------------|
| Clear owner per agent | ✅ | Every agent is a named TOML config assigned to projects; "the Board" (you) sits above all of it | None |
| Registry, visible | ✅ | `company.toml` + `agents/*.toml`, all versioned in Fossil and browsable via `fossil ui`. This is genuinely strong | None |
| Live monitoring | 🟡 | Logging to the GovernanceLog wiki page + `fossil ui` dashboard + per-ticket cost tracking — but pull-based and after-the-fact, no live stream of a running agent | Real-time tail/alert on the run log; tripwire alerts (see below) |
| Kill switch | 🟡 | "Stop the orchestrator process" + post-hoc agent suspension after N consecutive failures | Per-agent in-flight stop; auto-trigger on tripwires, not just failure count |

---

## Money

| Safeguard | Rating | RalphClip today | Recommended add-on |
|-----------|--------|-----------------|--------------------|
| Tiered spend caps | ✅ | Company → project → agent caps, hard-stop, checked before every dispatch, decimal math | None for compute; replicate the *tiers* at the payment rail for business funds |
| Limit enforced at the rail (not the prompt) | 🟡 | Cap is enforced against a **self-reported** cost parsed from each runtime's output and accumulated in REXX | Set hard spend limits at the provider (API billing caps / virtual cards); treat RalphClip's ledger as monitoring, not enforcement |
| Per-dispatch overshoot protection | 🟡 | Check happens *before* a dispatch whose true cost is only known *after* — a single run can exceed remaining headroom | Per-call max-token / max-cost ceilings at the adapter so no single dispatch can overshoot |
| Business-fund controls (payees, payments) | ❌ | Out of scope — RalphClip governs compute, not payments | Payee allowlist + per-txn/daily caps via virtual cards (Ramp/Mercury/Stripe); new payee = human approval |
| Deterministic decide/execute split for payments | ❌ | n/a | A non-LLM checker between "agent decides to pay" and "payment executes" |
| Duplicate-payment / idempotency guard | ❌ | n/a (retries are bounded for *work*, not for *payments*) | Idempotency keys on any money-moving action |
| Reconciliation / spend-velocity anomaly detection | ❌ | Cost is logged but not diffed against an external source of truth | Daily reconciliation job; velocity tripwire that pauses the orchestrator |

---

## Risk (security / legal / operational)

| Safeguard | Rating | RalphClip today | Recommended add-on |
|-----------|--------|-----------------|--------------------|
| Least privilege on files | 🟡 | Per-agent file-path scope in TOML, with a scope-auditor that auto-reverts violations | Enforce *before* the fact, not after — see sandboxing below |
| Detect-and-revert vs prevent | 🟡 | Violations are reverted via `git revert` **after** they happen — only undoes committed code, not side effects (secret reads, deletes outside the repo, network calls, data egress) | Sandbox the dangerous boundary so the action can't happen at all |
| Per-agent scoped credentials | ❌ | Agents dispatch through shell on the operator's machine, effectively with your full privileges and keys | Give each agent its own scoped identity/keys; never share the operator's environment |
| Sandboxing for code/browse agents | ❌ | No isolation described; `ADDRESS SYSTEM` runs commands as the user | Run code-executing / browsing agents in containers with no direct prod or secret access |
| Immutable audit trail | 🟡 | GovernanceLog is versioned and "append-only from the orchestrator's perspective" — but anything running as you (incl. a compromised agent) can edit `company.fossil` | Ship the log off-box to append-only/WORM storage |
| Outbound data / DLP controls | ❌ | None described | Egress filtering / secret-scanning on agent outputs before they leave the machine |
| Legal/contract gating | 🟡 | `delete` and `deploy` can require approval; "sign / agree to terms" is not a distinct gate | Add explicit gate types for anything creating legal exposure |
| Kill switch on tripwires | 🟡 | Suspension triggers on *consecutive failures* only | Trigger on spend velocity, error rate, outbound volume, sensitive-resource access |
| Cascade / circuit breaker between agents | ❌ | A bad leader-agent decomposition propagates downstream unchecked | Validation gate on epic decomposition; circuit breaker between dependent agents |
| Prompt-injection resistance | ❌ | Agents run with shell access; a steered agent → arbitrary command execution | Sandboxing (above) is the main mitigation; plus input provenance checks |

---

## Reputation

| Safeguard | Rating | RalphClip today | Recommended add-on |
|-----------|--------|-----------------|--------------------|
| Human-in-loop before external publish | 🟡 | `client-facing` can be an approval gate — right instinct, but it's a coarse **tag**; if a (possibly agent-created) ticket isn't tagged, the gate never fires | Make "has external effect" a validated property, not a manual tag; default-deny external actions |
| Outbound rate limiting | ❌ | None | Throttle all outbound (esp. bulk social/marketing from cheap models) to prevent one malfunction blasting your audience |
| Brand / tone validation pass | ❌ | A `content` gate type exists but is undefined; likely lint, not brand safety | A review pass (rules + reviewer model) on anything published under your name |
| Authority limits (no over-promising) | ❌ | Nothing constrains what an agent can commit you to (refunds, claims, pricing) | Policy guardrails on commitments; escalate sensitive cases to you |
| Hallucinated public-claim detection | ❌ | None | Fact/claim check on outbound public statements |

---

## Error (correctness / quality)

| Safeguard | Rating | RalphClip today | Recommended add-on |
|-----------|--------|-----------------|--------------------|
| Verification before "done" | 🟡 | Quality gates (lint/test/scope) must pass before a ticket closes — strong for code | Define real gates for non-code `gate_type`s; don't auto-trust |
| Self-reported completion | 🟡 | "Complete" = the agent emits a COMPLETE promise; gates decide whether to trust it. For outputs with no lint/test, this is trust-the-agent | Independent verifier (deterministic check or second agent) for non-code work |
| Version tracking of prompts/config | ✅ | Skills, agent configs, and code all versioned in Fossil | None — this is a real strength |
| Rollback | ✅ | `git revert` + `fossil undo`, automated on regressions | None |
| Runaway-loop bounding | ✅ | Ralph loop has a max iteration count; retries are budgeted | None |
| Evals for prompt/agent changes | ❌ | You can version a skill prompt, but nothing tests a changed prompt against expected behavior before it goes live | A regression/eval suite that a config change must pass before deploy |
| Canary / staged rollout of changes | ❌ | Changes go live directly | Run a changed agent on a small slice first |
| Error-rate / drift alerting | 🟡 | Escalation fires on consecutive failures; no broader drift monitoring | Alert on error-rate and output-drift trends, not just hard failures |

---

## What to build first (priority order)

Ranked by risk reduction per unit of effort, given a one-person operator:

1. **Provider-level spend caps + per-call ceilings.** The cheapest fix for the softest control. Makes the budget a real stop, not a ledger. (Money)
2. **Sandbox the agents / scoped credentials.** The biggest single risk reduction. Converts "the whole machine = the company" into a real trust boundary, and is the main mitigation for prompt injection. (Risk)
3. **Default-deny outbound + rate limit + a real external-publish gate.** Protects reputation from both a misfire and a mis-tagged ticket. (Reputation)
4. **Off-box append-only audit log.** Cheap; turns the audit trail from convention into evidence. (Risk)
5. **Eval suite for prompt/config changes.** Closes the one real hole in RalphClip's otherwise-strong error story. (Error)
6. **Tripwire-driven kill switch.** Auto-stop on velocity/error/outbound/sensitive-access, not just consecutive failures. (Foundation)

---

## Bottom line

RalphClip's **registry, version tracking, and rollback are excellent** — arguably better than heavier tooling because everything is local, transparent, and inspectable. Its **error controls are strong**; its **reputation and risk controls are thin**; and its **money control protects compute, not business funds.** None of the gaps require rewriting RalphClip — they're controls you add *around* it. Adopt it for orchestration and auditability; do **not** rely on it alone the moment agents touch real money, customer data, or your public name.
