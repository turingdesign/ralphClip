# RalphClip — Podman Sandbox Wrapper for LLM Agents

**Goal:** run every LLM-based agent dispatch (claude, mistral, trinity, gemini) inside an ephemeral, locked-down Podman container, without changing RalphClip's orchestrator, governance model, or quality gates.
**Date:** 2026-06-16

---

## 1. Design principles

1. **Preserve the adapter contract.** The orchestrator's dispatch loop expects `result.output`, `result.cost`, `result.success`, `result.complete`. The sandbox sits *underneath* the adapter and returns exactly that. The Ralph loop never knows it's there.
2. **Insert isolation at one seam.** All sandbox policy lives in a single launcher (`sandbox-run.sh`) plus per-agent TOML. `adapters.rex` gains ~30 lines; nothing else in RalphClip changes.
3. **Ephemeral per dispatch.** One throwaway container per Ralph-loop iteration (`podman run --rm`). This is the natural fit for RalphClip's fresh-context-per-iteration model — nothing persists, nothing cross-contaminates.
4. **Fail closed.** If the sandbox can't be set up correctly (image, key, proxy, or workdir missing), the dispatch **fails** — it never silently falls back to running unsandboxed.
5. **The orchestrator stays outside.** Quality gates, git commits, and Fossil/audit writes all run on the host, *after* the container exits. The container can't reach `company.fossil`, so "append-only audit log" becomes physically true, not a convention.

---

## 2. Where it plugs in

```
orchestrate.rex                     (unchanged)
        │  dispatch(agent, runtime, prompt)
        ▼
adapters.rex                        (+~30 lines: resolve policy, call shim, parse result)
        │  agent, runtime, image, workdir, profile, prompt
        ▼
sandbox/sandbox-run.sh   ◄────────  THE SEAM (all isolation policy)
        │  podman run --rm ...
        ▼
┌──────────────────────────────────────────────┐
│  ephemeral container  (ralphclip-agent:<rt>)  │
│   • ro /prompt   • rw /work (scoped)          │
│   • one capped API key   • no route but proxy │
│   • non-root, caps dropped, read-only rootfs  │
│   • hard timeout = kill switch                │
└──────────────────────────────────────────────┘
        │ stdout (output+cost), exit code, /work mutations
        ▼
adapters.rex builds result.*  →  orchestrate.rex runs gates, commits, logs (on host)
```

---

## 3. The boundary — what crosses, and how

This table is the conceptual core. Everything else is implementation.

| Direction | Carrier | Contents |
|-----------|---------|----------|
| **In** | read-only bind `/prompt` | the rendered prompt (skill + role + task + scope) |
| **In** | read-write bind `/work` | only the agent's scoped project directory |
| **In** | `--env-file` (one file) | exactly one scoped, capped API key for this agent |
| **In** | `HTTPS_PROXY` env | the only route out — an allowlisting egress proxy |
| **Out** | stdout | agent text output **including the cost marker** |
| **Out** | exit code | clean run (0) vs error (non-zero) |
| **Out** | `/work` mutations | the work product — already on the host via the bind mount |
| **Blocked** | — | `company.fossil`, your master `.env`, other projects, secrets, the open network |

The work product comes back *for free* through the `/work` bind mount; text and cost come back through stdout. That's why the orchestrator can keep doing gates + commits exactly as before.

---

## 4. Components

| Component | What it is | Lives in |
|-----------|-----------|----------|
| `sandbox-run.sh` | The launcher. Resolves a profile to concrete podman flags, runs the container, enforces the timeout, fails closed. | RalphClip install dir (`scripts/`) |
| `ralphclip-agent:<runtime>` images | Base image + per-runtime CLI (claude / vibe / gemini / trinity), pinned versions, non-root user, an `agent-entry` entrypoint. | Built once on host; rebuilt to upgrade a runtime |
| Egress proxy (per profile) | A CONNECT-allowlisting proxy (tinyproxy/squid) that is the *only* path to the internet. One per profile = one allowlist per profile. | Long-lived host containers |
| Internal networks (per profile) | `--internal` podman networks with **no** outbound route. Agents attach here; only the proxy bridges to the uplink. | Created once |
| Per-agent secret files | `~/.ralphclip/secrets/<agent>.env`, mode 600, one capped key each. Never committed, never the master env. | Host, outside the repo |
| `[sandbox]` TOML block | Per-agent profile + image + scope. Resolved by the existing rexx TOML lib. | `agents/*.toml`, versioned in Fossil |

---

## 5. End-to-end dispatch flow

```
1. orchestrate.rex decides: run agent=engineer-php (runtime=mistral) on ticket T-42.
2. adapters.rex (TOML already loaded) reads agent's [sandbox]: profile=standard,
   image=ralphclip-agent:mistral, scope=projects/paddockapp/plugins/**.
3. adapters.rex renders the prompt, writes it to /dev/shm/rc-...-prompt (mode 600).
4. adapters.rex calls: sandbox-run.sh engineer-php mistral <image> <workdir> <promptfile> standard
5. sandbox-run.sh PREFLIGHT (fail-closed): podman present? image exists? network exists?
   workdir readable? prompt readable? scoped key file exists?   any miss → exit non-zero.
6. sandbox-run.sh runs:  timeout --signal=KILL 900s  podman run --rm ...  ralphclip-agent:mistral mistral
7. In-container agent-entry reads /prompt, execs `vibe -p "<prompt>"`.
   CLI works inside /work, reaches api.mistral.ai ONLY via the proxy, prints output+cost to stdout.
8. Container exits. --rm cleans it up. stdout + exit code return to adapters.rex.
9. adapters.rex builds result.output / .cost / .success / .complete  (cost parser unchanged).
10. orchestrate.rex (on host) runs quality gates on /work, closes/repairs the ticket,
    records cost in the budget, appends the run + the sandbox manifest to GovernanceLog.
```

Steps 1, 2, 9, 10 are RalphClip as it is today. Steps 3–8 are the new seam.

---

## 6. Profiles

Three profiles cover the LLM agents. **Non-LLM runtimes (`script`/`bash`/`rexx`/`oorexx`) are deterministic and run un-sandboxed on the host by design** — this is a deliberate decision, not a gap; the `trusted` profile (`--network none`) exists in `sandbox-run.sh` if you ever want to containerise one anyway. A fifth profile, `local`, backs the offline
LLM lane (`zerostack-local`): agents join the `--internal` `egress-local`
network where the only reachable thing is `rc-ollama:11434` — no proxy, no
key, no internet (see docs/RUNTIME-ZEROSTACK.md).

| Knob | `standard` (agentic code) | `strict` (API-only) | `research` (open web) |
|------|---------------------------|---------------------|-----------------------|
| Typical runtimes | claude, mistral, grok | trinity, grok-api, fugu | gemini |
| Memory / CPU / PIDs | 2g / 2 / 256 | 1g / 1 / 128 | 2g / 2 / 256 |
| Timeout (hard kill) | 900s | 600s | 1200s |
| Network | `egress-standard` | `egress-strict` | `egress-research` |
| Allowlist | model APIs **+** package registries (npm, pypi, packagist) **+** github | model APIs only | **none — open web, every CONNECT logged** |
| Root FS | read-only | read-only | read-only |
| Caps | drop ALL, no-new-privileges | drop ALL, no-new-privileges | drop ALL, no-new-privileges |

> Note the deliberate exfiltration trade-off in `standard`: allowing package registries and github means a compromised code agent has somewhere to push data. The egress log records every destination; trim `standard.allow` to only what your agents genuinely fetch.

> **The honest hard case: open-web research agents.** A genuine "go research X on the web" agent can't be domain-allowlisted, because the whole point is reaching arbitrary sites — and that's the highest exfiltration risk. Two options: (a) give it a **broad-egress proxy that logs every destination**, accepting the risk in exchange for a full audit trail; or (b) front its web access with a **fetch service the orchestrator controls**, so the agent never browses directly. Pick per agent; don't let a research agent quietly inherit `standard`.

---

## 7. Implementation artifacts

### 7.1 TOML schema (per agent)

RalphClip's agent TOML is **flat** — the agent's name is the filename, and
keys sit at the top level (see `docs/CONFIG-REFERENCE.md`). The sandbox layer
adds one optional `[sandbox]` table, which `lib/toml.rex` flattens to
`sandbox.profile` / `sandbox.image`:

```toml
# agents/engineer-php.toml   (agent NAME = "engineer-php")
role    = "Senior PHP Engineer"
runtime = "mistral"
model   = "devstral-2"
projects = ["bricksfit"]
budget_usd = 45.00
allowed_paths   = ["includes/", "elements/", "tests/"]
forbidden_paths = ["vendor/", ".git/"]

# Optional — omit entirely to get the runtime defaults
# (claude/mistral/grok → standard, trinity/grok-api/fugu → strict,
#  gemini → research):
[sandbox]
profile = "standard"                 # standard | strict | research | trusted
image   = "ralphclip-agent:mistral"  # default: ralphclip-agent:<runtime>
```

Sandboxing is **on by default for every LLM runtime** — it is wired into
`adapters.rex`, not switched on per agent. There is no `enabled` flag and no
company-level `[sandbox]` block: the launcher fails closed (a missing image,
network, proxy, or key aborts the dispatch; nothing ever falls back to an
un-sandboxed run). The `/work` bind mount is the agent's `working_dir`
resolved by the orchestrator, exactly as before.

### 7.2 Containerfile (base + per-runtime)

```dockerfile
# Containerfile.base
FROM docker.io/library/debian:stable-slim
RUN useradd -m -u 1000 agent && \
    apt-get update && apt-get install -y --no-install-recommends ca-certificates curl && \
    rm -rf /var/lib/apt/lists/*
COPY agent-entry /usr/local/bin/agent-entry
RUN chmod 0755 /usr/local/bin/agent-entry
USER agent
WORKDIR /work
ENTRYPOINT ["/usr/local/bin/agent-entry"]
```

```dockerfile
# Containerfile.mistral  (one per runtime; pin the CLI version — this also
# pins the agent runtime, which closes part of the version-tracking gap)
FROM ralphclip-agent:base
USER root
RUN curl -fsSL https://example/install-vibe.sh | sh -s -- --version 1.4.2
USER agent
```

```bash
#!/usr/bin/env bash
# agent-entry  — image entrypoint. $1 = runtime.
# RULE: only the CLI may write stdout; everything else goes to stderr,
# so adapters.rex's cost parser sees a clean stream.
set -euo pipefail
prompt="$(cat /prompt)"
case "$1" in
  claude)  exec claude  -p "$prompt" ;;
  mistral) exec vibe    -p "$prompt" ;;
  gemini)  exec gemini  -p "$prompt" ;;
  trinity) exec trinity-cli --stdin <<<"$prompt" ;;
  *) echo "agent-entry: unknown runtime '$1'" >&2; exit 1 ;;
esac
```

### 7.3 Egress proxy + networks (one-time host setup)

```bash
# Internal networks have NO route to the internet.
podman network create --internal egress-standard
podman network create --internal egress-strict

# A proxy per profile: each sits on its internal net AND has outbound,
# and carries its own allowlist. Agents reach the world only through it.
podman run -d --name egress-proxy-standard --restart=always \
  -v ./egress/standard.allow:/etc/tinyproxy/filter:ro,Z \
  -v ./egress/tinyproxy.conf:/etc/tinyproxy/tinyproxy.conf:ro,Z \
  docker.io/vimagick/tinyproxy
podman network connect egress-standard egress-proxy-standard

podman run -d --name egress-proxy-strict --restart=always \
  -v ./egress/strict.allow:/etc/tinyproxy/filter:ro,Z \
  -v ./egress/tinyproxy.conf:/etc/tinyproxy/tinyproxy.conf:ro,Z \
  docker.io/vimagick/tinyproxy
podman network connect egress-strict egress-proxy-strict
```

```
# egress/tinyproxy.conf (essentials)
Port 3128
FilterDefaultDeny Yes          # deny everything not in the allow file
Filter "/etc/tinyproxy/filter"
FilterExtended On

# egress/standard.allow  (code agents)
^api\.anthropic\.com$
^api\.mistral\.ai$
^openrouter\.ai$
^registry\.npmjs\.org$
^pypi\.org$
^files\.pythonhosted\.org$
^repo\.packagist\.org$

# egress/strict.allow  (research/browse — model endpoint only)
^openrouter\.ai$
```

> Proxy host name per profile is `egress-proxy-<profile>`; the launcher sets `HTTPS_PROXY` to match. Squid is a heavier alternative with cleaner `acl dstdomain` rules if you outgrow tinyproxy.

### 7.4 The launcher — `sandbox/sandbox-run.sh`

```bash
#!/usr/bin/env bash
# Run ONE LLM agent dispatch inside an ephemeral Podman container.
# Contract:  stdout = agent output (incl. cost)  |  stderr = diagnostics  |
#            exit 0 = ran clean, non-zero = failed (fail-closed).
set -euo pipefail

AGENT="${1:?agent}"; RUNTIME="${2:?runtime}"; IMAGE="${3:?image}"
WORKDIR="${4:?workdir}"; PROMPT_FILE="${5:?prompt file}"; PROFILE="${6:?profile}"

# Profile -> concrete limits (policy is auditable in one place).
case "$PROFILE" in
  standard) MEM=2g; CPUS=2; PIDS=256; TIMEOUT=900; NET=egress-standard; PROXY=egress-proxy-standard ;;
  strict)   MEM=1g; CPUS=1; PIDS=128; TIMEOUT=600; NET=egress-strict;   PROXY=egress-proxy-strict   ;;
  *) echo "sandbox: unknown profile '$PROFILE'" >&2; exit 90 ;;
esac

SECRET_FILE="${RALPHCLIP_SECRETS:-$HOME/.ralphclip/secrets}/${AGENT}.env"

# --- fail-closed preflight: any miss aborts the dispatch, no fallback ---
command -v podman >/dev/null || { echo "sandbox: podman missing"        >&2; exit 91; }
podman image   exists "$IMAGE" || { echo "sandbox: image $IMAGE missing" >&2; exit 92; }
podman network exists "$NET"   || { echo "sandbox: net $NET missing"      >&2; exit 93; }
[[ -d "$WORKDIR"     ]] || { echo "sandbox: workdir missing"             >&2; exit 94; }
[[ -r "$PROMPT_FILE" ]] || { echo "sandbox: prompt missing"              >&2; exit 95; }
[[ -r "$SECRET_FILE" ]] || { echo "sandbox: no scoped key for $AGENT"    >&2; exit 96; }

# --- audit line (no secret value) for GovernanceLog ---
echo "sandbox: agent=$AGENT runtime=$RUNTIME image=$IMAGE profile=$PROFILE \
net=$NET mem=$MEM cpus=$CPUS pids=$PIDS timeout=${TIMEOUT}s workdir=$WORKDIR" >&2

# --- run. host `timeout` is the hard kill switch; --rm cleans up always ---
exec timeout --signal=KILL "${TIMEOUT}s" \
  podman run --rm --name "rc-${AGENT}-$$" \
    --userns keep-id \
    --read-only --tmpfs /tmp:rw,size=256m \
    --volume "${WORKDIR}:/work:rw,Z" \
    --volume "${PROMPT_FILE}:/prompt:ro,Z" \
    --env-file "$SECRET_FILE" \
    --env "HTTPS_PROXY=http://${PROXY}:3128" \
    --env "HTTP_PROXY=http://${PROXY}:3128" \
    --network "$NET" \
    --memory "$MEM" --cpus "$CPUS" --pids-limit "$PIDS" \
    --cap-drop ALL --security-opt no-new-privileges \
    --workdir /work \
    "$IMAGE" "$RUNTIME"
```

### 7.5 `adapters.rex` integration (illustrative)

```rexx
/* The only change: LLM runtimes dispatch through the sandbox shim.        */
/* Script/rexx runtimes keep their existing direct path.                   */
sandboxed. = 0
sandboxed.claude = 1; sandboxed.mistral = 1; sandboxed.gemini = 1; sandboxed.trinity = 1

dispatch_llm: procedure expose result.
  parse arg agent, runtime, image, workdir, profile, prompt
  /* prompt -> tmpfs file (mode 600); never goes on the host arg list */
  pfile = '/dev/shm/rc-'agent'-'time('s')'.prompt'
  call charout pfile, prompt; call stream pfile, 'c', 'close'
  address system '/bin/chmod 600' pfile

  cmd = 'sandbox/sandbox-run.sh' agent runtime image '"'workdir'"' pfile profile
  address system cmd with output stem out. error stem err.
  run_rc = rc
  address system '/bin/rm -f' pfile

  result.output   = collect(out.)                 /* join out.1..out.n     */
  result.success  = (run_rc = 0)                  /* timeout/preflight = 0 */
  result.cost     = parse_cost(result.output)     /* EXISTING parser       */
  result.complete = (pos('<promise>COMPLETE</promise>', result.output) > 0)
  return
```

---

## 8. Cross-cutting guarantees

- **Fail-closed is the whole point.** Exit codes 90–96 mean "could not sandbox" → the orchestrator treats it as a failed dispatch and (after N) escalates. There is no code path that runs an LLM agent without the box.
- **Audit manifest.** The launcher emits a one-line manifest (image, profile, network, limits, timeout — never the key) to stderr; `adapters.rex` forwards it for the GovernanceLog entry. Now every dispatch has a record of *exactly what isolation was applied*.
- **Cost passthrough is sacred.** Only the CLI writes stdout; the entrypoint and launcher write diagnostics to stderr. If anything leaks onto stdout, the existing cost parser breaks — so keep that rule.
- **Rootless + `--userns keep-id`.** Run rootless so a container escape lands as your unprivileged host user, and `keep-id` so files the agent writes to `/work` are owned by you, not by container-root.
- **`:Z` on bind mounts** relabels for SELinux hosts (Fedora/RHEL); harmless elsewhere. Drop if your host has SELinux disabled and you hit issues.
- **Version pinning doubles as a control.** Because each runtime CLI is pinned in its image, rebuilding the image is a versioned, rollback-able event — which partially closes the "no eval for agent/runtime changes" gap from the earlier analysis.

---

## 9. What actually changes in RalphClip

| Change | Size | Risk |
|--------|------|------|
| Add `sandbox/sandbox-run.sh` | ~40 lines | new file, isolated |
| Add `agent-entry` + `Containerfile.*` | small | build-time only |
| Add `[sandbox]` block to TOML + lib resolver | small | additive, defaults off-safe |
| Route LLM runtimes through the shim in `adapters.rex` | ~30 lines | the one in-loop change |
| One-time host setup: networks, proxies, images, secret files | runbook | operational |

**Unchanged:** `orchestrate.rex`, the governance engine, budget gates, quality gates, Fossil, the dispatch loop, the ticket lifecycle. That's the design win — isolation bolts onto the adapter seam and leaves the company model intact.

**Suggested build order:** (1) base + one runtime image; (2) `sandbox-run.sh` with preflight, tested by hand; (3) one internal net + one allowlist proxy; (4) wire one agent through `adapters.rex` end-to-end; (5) add the second profile; (6) flip `fail_closed = true` and remove the legacy direct path for LLM runtimes.

---

## 10. Decisions to confirm before building

1. **Host OS.** Linux native is ideal (rootless, fast). On macOS/Windows this all runs inside the Podman-machine VM — works, but you're two layers deep and bind mounts cross the VM boundary (slower, occasional permission friction).
2. **Research agents.** Do any agents need open-web access? If so, decide per agent between a logged broad-egress proxy and an orchestrator-controlled fetch service (§6) — don't let them default to `standard`.
3. **Secret store.** Per-agent `.env` files (shown here) vs `podman secret` vs an external vault. Files are simplest; podman secrets keep keys out of env entirely.
4. **Package access.** Do code agents really need live npm/pypi at dispatch time, or can deps be pre-baked into the image? Pre-baking shrinks the allowlist (and the attack surface) further.
