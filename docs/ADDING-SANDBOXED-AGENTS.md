# Adding a New Agent (sandboxed)

A practical guide to standing up a new agent — what to decide, what to write,
and a complete worked example (a **data analyst**). This complements the repo's
`docs/CREATING-AGENTS.md` (which covers writing ooRexx analysis agents); this
document is about adding any agent that runs under the Podman sandbox.

## The mental model

An agent is six decisions:

| Piece | Question | Where it lives |
|-------|----------|----------------|
| **runtime** | Which engine does the work? (`claude`, `mistral`, `gemini`, `trinity`, `grok`, `grok-api`, `fugu`, `script`, `rexx`) | agent TOML `runtime` |
| **image** | What tools must be in the box? (Node CLI, Python, etc.) | `images/Containerfile.<name>` → `sandbox.image` |
| **profile** | How much network does it get? | `sandbox.profile` (defaults by runtime) |
| **scope** | Which files can it see/write? | `allowed_paths`/`forbidden_paths` (soft scope); `/work` = the project `working_dir` (hard boundary) |
| **key** | Which capped credential? | `~/.ralphclip/secrets/<agent>.env` |
| **role prompt** | What is it told to do? | `skills/<skill>.md` |

The sandbox enforces scope, key, network, and resource limits; the role prompt
shapes behaviour. Keep them aligned — e.g. don't tell an agent to "fetch live
data" if you put it on the `strict` profile.

## Step by step

1. **Pick the runtime.** Match the job to the runtime spectrum (free/local →
   premium/smart). Analysis & reporting → `claude`; bulk code → `mistral`;
   open-web research → `gemini`; cheap reasoning/QA → `trinity`; agentic coding
   that edits files → `grok` (xAI's official Grok Build CLI); lightweight Grok
   review/QA with just an API key → `grok-api` (HTTP, no edits); planning/
   decomposition via a multi-model orchestrator → `fugu` (HTTP, no edits,
   advisory lanes — see `RUNTIME-FUGU.md`); deterministic
   checks → `script`/`rexx` (these run locally, not sandboxed).

   Reuse a runtime image (`ralphclip-agent:claude` / `:mistral` / `:gemini` /
   `:trinity` / `:grok` / `:grok-api` / `:fugu` / `:zerostack`) if the agent only needs that engine.

2. **Choose the profile** (network posture). Default is by runtime; override per
   agent only if needed:

   | Profile | Egress | Use it for |
   |---------|--------|-----------|
   | `standard` *(default for claude/mistral/grok)* | domain allowlist (`egress/standard.allow`) | code & analysis agents |
   | `strict` *(default for trinity/grok-api/fugu)* | allowlist, model endpoints only | low-trust / bulk agents |
   | `research` *(default for gemini)* | **all destinations, logged** | open-web research only |
   | `trusted` | none (`--network none`) | agents that only transform local files |

   Principle: give the **least** network that lets the job succeed. Only the
   research agent gets open web, and its output is treated as untrusted.

3. **Choose or build the image.** Reuse a runtime image
   (`ralphclip-agent:claude` / `:mistral` / `:gemini` / `:trinity`) if the agent
   only needs the CLI. Build a derived image when it needs extra tools (e.g.
   Python). Pattern:

   ```dockerfile
   FROM ralphclip-agent:base       # or :claude to keep the LLM CLI
   USER root
   RUN apt-get update && apt-get install -y --no-install-recommends <tools> \
       && apt-get clean && rm -rf /var/lib/apt/lists/*
   USER agent
   ```

   Pre-bake dependencies so the agent needs no package-registry access at run
   time (lets you keep it on `standard`/`strict`).

4. **Scope it.** The container's `/work` bind mount is the agent's
   `working_dir` as resolved by the orchestrator — point that at the narrowest
   directory holding the agent's inputs and outputs; it is the *only* host
   path the container can read or write. `allowed_paths`/`forbidden_paths`
   remain the soft scope within it. Keep secrets and unrelated projects out.

5. **Give it a capped key.** Create `~/.ralphclip/secrets/<agent>.env` with a
   provider key scoped/limited to this agent, then `chmod 600`. If you skip the
   file, the sandbox falls back to passing through the host's provider key var
   (e.g. `ANTHROPIC_API_KEY`) — convenient, but a per-agent capped key is the
   safer default.

   **Fallback runtimes share this file.** If the agent TOML sets
   `fallback_runtime`, the fallback dispatch looks up the *same*
   `<agent>.env` — include the fallback provider's key in it too, or every
   fallback attempt dies at the key check inside the container and burns a
   retry.

6. **Write the role prompt** as `skills/<skill>.md` (template below) and
   reference it from the agent TOML.

7. **Build & smoke-test:**

   ```bash
   podman build -t ralphclip-agent:<name> -f images/Containerfile.<name> images/
   mkdir -p /tmp/scope && echo 'Say hello and print your cost.' > /dev/shm/t.prompt
   sandbox/sandbox-run.sh <agent> <runtime> ralphclip-agent:<name> /tmp/scope /dev/shm/t.prompt <profile>
   ```

## How the profile gets applied

This wiring is **already applied** in this tree. `orchestrate.rex` reads the
agent TOML's optional `[sandbox]` table and `lib/worker.rex` sets it on the
task adapter, so resolution is: per-agent `sandbox.profile` → otherwise the
**runtime default** (`gemini`→research, `trinity`/`grok-api`/`fugu`→strict, else
standard). Same for the image: `sandbox.image` → `ralphclip-agent:<runtime>`.
`agentName` is set automatically from the TOML filename and resolves the
scoped key file — you don't wire anything by hand; just add the `[sandbox]`
table when you want a non-default profile or image.

## Reusable role-prompt template

Save as `skills/<skill>.md`:

```markdown
# Skill: <skill-name>

You are a **<role>** agent. You work inside `/work` and may only read/write there.
<one line on tools available, e.g. "You have Python with pandas available.">

## Your task
{{TASK}}

## Inputs
- <where the inputs are, what formats, what NOT to assume>

## How to work
1. <inspect before acting>
2. <produce the artifact, save it to /work>
3. <keep reasoning auditable: print intermediates / save figures>

## Boundaries
- Only read/write within `/work`.
- Do not fabricate; if something can't be determined, say so.
- State any assumption you make and proceed.

## Done signal
End your final message with exactly:
<promise>COMPLETE</promise>
```

The `<promise>COMPLETE</promise>` marker is what RalphClip's completion check
looks for, so every role prompt must end with it.

---

## Worked example: a data-analyst agent

Goal: an agent that reads a dataset, runs Python analysis, and writes a report —
fully sandboxed, no access to anything but its analysis folder.

**1. Image** — `images/Containerfile.analyst` (Claude CLI + Python data stack,
dependencies pre-baked so it needs no pypi at run time):

```dockerfile
FROM ralphclip-agent:base
USER root
RUN npm install -g @anthropic-ai/claude-code@latest
RUN apt-get update && \
    apt-get install -y --no-install-recommends python3 python3-pip python3-venv && \
    apt-get clean && rm -rf /var/lib/apt/lists/* && \
    pip3 install --no-cache-dir --break-system-packages \
        pandas numpy matplotlib openpyxl tabulate
USER agent
```

Build it:
```bash
podman build -t ralphclip-agent:analyst -f images/Containerfile.analyst images/
```

**2. Agent config** — `agents/data-analyst.toml`:

```toml
# agents/data-analyst.toml   (agent NAME = filename — there is no `name` key)
# RalphClip agent config is FLAT top-level keys; no [agent] section.
role    = "Analyses datasets in /work and produces a markdown findings report."
runtime = "claude"
model   = "claude-sonnet-4-6"
skill   = "analyze-data"             # skills/analyze-data.md
projects = ["insights"]              # project code(s) from company.toml
budget_usd = 20.00

# Scope = RalphClip soft-scope (enforced by the scope-auditor gate + prompt).
# /work itself is the project's working_dir; these narrow what the agent touches.
allowed_paths   = ["analysis/"]
forbidden_paths = [".git/", "config/"]

trigger = "ticket"

# --- sandbox layer (THIS REPO's addition; see docs/INTEGRATION.md) -------
[sandbox]
profile = "standard"                 # allowlist; only the model API is needed
image   = "ralphclip-agent:analyst"
```

**3. Key** — `~/.ralphclip/secrets/data-analyst.env` (then `chmod 600`):

```
ANTHROPIC_API_KEY=<a capped key>
```

**4. Role prompt** — `skills/analyze-data.md` (provided in this bundle). It tells
the agent to inspect first, write/run Python in `/work`, save charts to
`/work/figures/`, and write `/work/REPORT.md`, ending with the completion marker.

**5. Run it.** Put the data in the scoped folder and dispatch:

```bash
mkdir -p projects/insights/analysis/figures
cp ~/Downloads/sales.csv projects/insights/analysis/

# via the orchestrator (normal path): assign a ticket to data-analyst, then
rexx orchestrate.rex

# or smoke-test the sandbox directly:
printf 'Analyse sales.csv: top revenue drivers and any monthly anomalies.\n' \
  > /dev/shm/analyst.prompt
sandbox/sandbox-run.sh data-analyst claude ralphclip-agent:analyst \
  projects/insights/analysis /dev/shm/analyst.prompt standard
```

**What's contained:** the agent can read only `projects/insights/analysis/`,
reach only the allowlisted model endpoint, use only its capped key, run at most
its CPU/memory/PID budget, and is killed at the profile timeout. Its report
lands in `projects/insights/analysis/REPORT.md` on your host, owned by you —
ready for a human or a downstream gate to review.

### Variations on the same recipe

- **SQL analyst:** add a DB client to the image and add the DB host to a custom
  allowlist; or pre-export to CSV and keep it `trusted` (no network).
- **Spreadsheet/report agent (no model needed):** `runtime = "script"` or
  `"rexx"` — these run locally (unsandboxed) and are the right tool for purely
  deterministic transforms.
- **Research-backed analyst:** keep analysis on `standard`, and if it needs the
  open web, split it into two agents — a `gemini` researcher (research profile,
  untrusted output) feeding a `claude` analyst behind a review gate. Don't give
  one agent both open web and your sensitive data.
