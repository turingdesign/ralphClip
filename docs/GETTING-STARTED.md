# Getting Started: Setup, Verification, and Your First Runs

A detailed, do-this-then-that path from a bare Ubuntu machine to confidently
running RalphClip. It is deliberately test-heavy: every stage ends with a
**checkpoint** that proves the stage worked before you build on it, and the
first "projects" are graduated exercises chosen so early mistakes cost
nothing.

Time budget: 60–90 minutes to the end of Stage 5; the exercises in Stage 6
are 15–30 minutes each.

Related docs: [INSTALL.md](../INSTALL.md) (per-tool install detail),
[TUTORIAL.md](TUTORIAL.md) (full company build),
[PROJECT-GUIDE.md](PROJECT-GUIDE.md) (projects & getting files to agents),
[SANDBOX-ARCHITECTURE.md](SANDBOX-ARCHITECTURE.md) (isolation design).

---

## Stage 0 — Prerequisites

On Ubuntu 24.04:

```bash
sudo apt update
sudo apt install -y fossil oorexx podman jq curl git
```

You also need **at least one** LLM runtime credential. For learning, the
cheapest path is one of:

- **Gemini CLI** — free tier, good for research agents:
  `npm install -g @google/gemini-cli` (needs Node 20+), log in on first use.
- **Trinity via OpenRouter** — no CLI at all, just
  `export OPENROUTER_API_KEY=...` (trinity-mini is ~¢-level per task).

(Claude Code / Mistral Vibe / Grok / Sakana Fugu can come later — see
INSTALL.md. Nothing below requires a paid key until Stage 6, Exercise 3.)

**Checkpoint 0:**

```bash
fossil version && rexx -e 'say "ooRexx OK"' && podman --version && jq --version
```

All four must print versions. If `rexx` is missing, install ooRexx from the
distro package or SourceForge (INSTALL.md §2).

---

## Stage 1 — Install RalphClip

```bash
git clone https://github.com/turingdesign/ralphClip.git ~/ralphclip
export RALPHCLIP_HOME=~/ralphclip        # add to ~/.bashrc for permanence
```

If you downloaded a zip instead of cloning, restore the executable bits git
web-uploads lose (harmless but tidy — everything is invoked via
`bash`/`rexx` anyway):

```bash
find ~/ralphclip -name '*.sh' -exec chmod +x {} +
chmod +x ~/ralphclip/sandbox/images/agent-entry
```

**Checkpoint 1 — the shipped test suites.** These need no API keys and spend
no money:

```bash
cd ~/ralphclip
rexx tests/test-unit.rex          # unit suite: expect 0 failed
bash tests/test-dry-run.sh        # integration: temp Fossil repo + --dry-run
bash tests/test-regressions.sh    # real runs against a stub podman: expect 0 failed
```

Both green? RalphClip's core (TOML parsing, Fossil helpers, scheduling,
dry-run pipeline) works on your machine. If `test-dry-run.sh` fails on
`fossil sql`, your Fossil is old — install a current binary (INSTALL.md §1).

---

## Stage 2 — Build and prove the sandbox

All LLM agents run inside rootless Podman containers. Build the images,
networks, and egress proxies once:

```bash
cd ~/ralphclip/sandbox
./setup-sandbox.sh
```

Read its output: it warns if cgroup v2 delegation is missing (fix shown
in-line; needed for CPU/memory caps to bind).

**Checkpoint 2 — the isolation proof.** Do not skip this. It runs containers
with the production flags and verifies the invariants that make the sandbox
worth having:

```bash
./verify-sandbox.sh
```

Expected: PASS on all of — /work scoping, company.fossil unreachable,
allowlist blocks a non-listed domain, research proxy logs destinations,
timeout kills a hung run, read-only rootfs, no-network has no egress. **If
anything FAILs, stop and fix it before ever dispatching a real agent** — the
script's whole purpose is to catch a broken boundary while it's still free.

---

## Stage 3 — Scoped keys

Give each future agent its own key file rather than one god-key in your
shell:

```bash
mkdir -p ~/.ralphclip/secrets && chmod 700 ~/.ralphclip/secrets
# example for a gemini research agent you'll create in Stage 6:
cp ~/ralphclip/sandbox/secrets/researcher.env.example ~/.ralphclip/secrets/researcher.env
chmod 600 ~/.ralphclip/secrets/researcher.env
$EDITOR ~/.ralphclip/secrets/researcher.env      # paste the real key
```

Rule to remember: the sandbox looks for
`~/.ralphclip/secrets/<agent-name>.env` first, then falls back to the
provider env var (`GEMINI_API_KEY`, `OPENROUTER_API_KEY`, …). If an agent
has a `fallback_runtime`, its `.env` must contain the fallback provider's
key too.

**Checkpoint 3 — one manual sandboxed dispatch**, before any orchestration:

```bash
cd ~/ralphclip/sandbox
echo 'Say hello in five words.' > /dev/shm/t.prompt
mkdir -p /tmp/testspace
./sandbox-run.sh researcher gemini ralphclip-agent:gemini /tmp/testspace /dev/shm/t.prompt research
```

You should see a `sandbox-manifest:` line on stderr (the audit record) and
the model's reply on stdout. Exit code 0. If it exits 90–97 instead, the
message names exactly what's missing (unknown profile / no podman / image
missing / network missing / workdir missing / prompt missing / no key /
proxy not running) — each maps to a stage above.

---

## Stage 4 — Create a learning company

Keep your first company disposable — the point is building experience, not
production output.

```bash
mkdir -p ~/learn-co && cd ~/learn-co
bash ~/ralphclip/setup.sh
```

`setup.sh` scaffolds everything the hard-won way so you don't have to:
Fossil repo + workspace checkout, the custom ticket columns, and the seed
wiki pages (Budget, GovernanceLog, OrgChart, AgentLearnings, a project
Context page, and goal G001). Answer its prompts with small numbers — e.g.
company budget $5.

Then configure agents with the wizard (no AI needed):

```bash
cd ~/learn-co/workspace
rexx ~/ralphclip/setup-wizard.rex
```

**Checkpoint 4:**

```bash
rexx ~/ralphclip/orchestrate.rex --preflight
```

Expect `All checks passed.` For sandboxed runtimes this verifies podman, the
runtime image, and a reachable key per agent; it also checks every
working_dir exists. Fix anything it names — preflight failures are exactly
the things that would have wasted a paid dispatch.

---

## Stage 5 — The two no-cost rehearsals

**Rehearsal A — dry run.** Full discovery, wave scheduling, prompt building,
budget checks; zero dispatch:

```bash
rexx ~/ralphclip/orchestrate.rex --dry-run
```

Read the plan it prints: which agent claims which ticket, in which wave.
Claimed tickets are released back to open afterwards. If the plan surprises
you, fix config now — this is the cheapest possible feedback loop, and it's
worth deliberately breaking things here (rename a skill file, misspell a
project code) just to see how failures present.

**Rehearsal B — a script agent run.** Script agents cost $0 and are
deterministic, so use one for your first *real* dispatch. The wizard can
create one, or write a 5-line agent yourself:

```toml
# workspace/agents/greeter.toml
role = "Greeter"
runtime = "script"
script = "scripts/greet.sh"
budget_usd = 0.00
projects = ["<your project code>"]
```

```bash
mkdir -p scripts
cat > scripts/greet.sh << 'EOF'
#!/bin/bash
echo "Hello from a RalphClip script agent."
echo "<promise>COMPLETE</promise>"
EOF

fossil ticket add type=task title="Say hello" assignee=greeter \
  project=<your project code> status=open

rexx ~/ralphclip/orchestrate.rex
```

**Checkpoint 5:** the ticket closes; `fossil ui` shows the run on the
timeline and the dispatch in the GovernanceLog wiki page. You have now seen
the full loop — ticket → claim → dispatch → COMPLETE promise → close →
audit trail — without spending a cent or touching a model.

---

## Stage 6 — Graduated exercises (building experience)

Each exercise adds exactly one new concept. Keep budgets tiny.

### Exercise 1 — one LLM agent, one ticket (~$0)

*New concept: a sandboxed LLM dispatch under orchestration.*

Add a gemini research agent (free tier) via `rexx ~/ralphclip/add-agent.rex`
or by hand (`runtime = "gemini"`, a `skill`, `budget_usd = 1.00`), create one
ticket — "Research: three popular Fossil SCM workflows; write findings to
notes/fossil-workflows.md" — and run the orchestrator. Then inspect all four
places the run left traces: the closed ticket, the file in the project
working_dir, `runs/`, and the egress audit log
(`tail ~/.ralphclip/logs/egress-research/tinyproxy.log` — every site it
touched, logged).

### Exercise 2 — a two-agent pipeline with a gate (~$0)

*New concepts: `after:` triggers and quality gates.*

Add a script agent `word-counter` with `trigger = "after:researcher"` that
fails (no COMPLETE promise) if the notes file is under 100 words, and wire a
`[governance.gates]` pipeline so failure reopens the ticket. Run it; then
shorten the file by hand and run again to watch the gate catch it. The
domarketing example (`examples/domarketing/`) shows fuller versions of this
pattern, including `scripts/word-count-checker.rex`.

### Exercise 3 — a paid model with a real budget cap (~$0.10)

*New concepts: budget gates and cost accounting.*

Add a trinity-mini agent (`runtime = "trinity"`, `model = "trinity-mini"`,
`budget_usd = 0.25`), give it two or three small decomposition or QA tickets,
and run until the cap trips. Watch `BUDGET HOLD` appear in the GovernanceLog
and the Budget wiki page update. This is the governance model doing its job
on purpose.

### Exercise 4 — approval flow (~$0)

*New concept: human-in-the-loop.*

Add `require_approval = ["deploy"]` under `[governance]`, create a
`type=deploy` ticket, run — it parks as `awaiting-approval`. Approve it from
`fossil ui` (or the escalation flow) and run again. Nothing irreversible
should ever bypass this lane in a real company.

### Exercise 5 — study a shipped example, then graduate

Also try the wiki front door: author an `Intake/<code>` charter page with a
goal and an attached file, run `charter-intake.rex --dry-run`, then for real,
and approve it from the page ([CHARTER-INTAKE.md](CHARTER-INTAKE.md)).

Read `examples/printfarm/README.md` — it demonstrates the durable-actuation
machinery (exclusive resources, reconcile scripts, in-flight tickets) on a 3D
print farm. Then build your first real company with
[TUTORIAL.md](TUTORIAL.md), and set up its projects with
[PROJECT-GUIDE.md](PROJECT-GUIDE.md).

---

## Troubleshooting quick table

| Symptom | Likely cause / fix |
|---------|--------------------|
| `sandbox: image '…' missing` (exit 92) | run `sandbox/setup-sandbox.sh` |
| `sandbox: egress proxy … not running` (exit 97) | proxies stopped (reboot?) — re-run `setup-sandbox.sh`, it's idempotent |
| `sandbox: no key for '<agent>'` (exit 96) | create `~/.ralphclip/secrets/<agent>.env` or export the provider var |
| preflight FAIL `sandbox image not built` | same as exit 92 |
| preflight FAIL `working_dir does not exist` | `mkdir -p` it / fix the path in company.toml or the agent TOML |
| agent runs but ticket never closes | output lacked `<promise>COMPLETE</promise>` — check the skill file states the protocol; read the run log under `runs/` |
| `[preflight] WARN: unknown runtime` | typo in `runtime =`, or the runtime isn't in `knownRuntimes` |
| everything dispatches un-throttled | you invoked orchestrate.rex directly from cron — use `bin/ralphclip-run.sh` (single-writer lock) |
| resource limits ignored in containers | cgroup v2 delegation missing — setup-sandbox.sh printed the fix |

---

## The habits that make this system safe

1. **Never skip `verify-sandbox.sh`** after touching Podman, images, or
   networks.
2. **`--preflight` then `--dry-run`** before every config change goes live.
3. **Small budgets everywhere**; raise them only after watching a cap trip.
4. **Read the GovernanceLog** — it is the narrative of what your company did
   and refused to do.
5. **Throwaway company first** for every new runtime or major feature —
   exactly what you built in Stage 4.
