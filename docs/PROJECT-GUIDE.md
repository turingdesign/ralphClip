# Project Guide: Setting Up a Project and Getting Files & Context to Agents

This guide answers two questions precisely:

1. **How do I set up a new project?**
2. **How do I make files, documents, and context available to the project's
   agents — and how do I control what they can and cannot touch?**

It assumes a working company (if you don't have one yet, do
[GETTING-STARTED.md](GETTING-STARTED.md) first, then
[TUTORIAL.md](TUTORIAL.md)).

---

## Part 1 — What a "project" is in RalphClip

A project is three things, and it helps to keep them mentally separate:

| Piece | Lives where | Holds |
|-------|-------------|-------|
| **Project config** | `[projects.<code>]` in `workspace/company.toml` | budget, working_dir, context wiki page, goals |
| **Working directory** | anywhere on disk (its own **git** repo) | the actual files agents read and edit |
| **Company state** | the Fossil repo (`company.fossil`) | tickets, goals, wiki context, budget ledger, governance log |

Agents never work "in the workspace". They work in the project's
**working_dir**, and everything they know arrives through the **prompt** the
orchestrator assembles plus the **files in that directory**.

---

## Part 2 — Setting up a new project

### Option 0: the wiki-charter way (most automated)

Author an `Intake/<code>` wiki page with goals, type, budget, and attached
files; approve the plan the intake agent writes back; everything below —
working_dir, context/goal pages, company.toml block, a fresh team, seed
tickets — is provisioned for you. See [CHARTER-INTAKE.md](CHARTER-INTAKE.md).
The manual paths below remain useful for understanding what it does.

### Option A: the interactive way

From inside your company workspace:

```bash
cd ~/my-company/workspace
rexx ~/ralphclip/add-project.rex
```

It prompts for the project code, client, working directory, budget, and goal;
shows every existing agent and lets you assign them (`all`, a list of names,
or `none`); then appends the `[projects.<code>]` block to `company.toml`,
seeds the wiki pages, and updates the chosen agents' `projects = [...]` lists.

### Option B: the manual way (know what's actually happening)

**1. Add the project block to `workspace/company.toml`:**

```toml
[projects.paddockapp]
client = "Paddock Pty"
budget_usd = 60.00
working_dir = "~/projects/paddockapp"       # where the FILES live
context_wiki = "Projects/PaddockApp/Context" # prose context, injected into prompts
goals = ["G002"]
```

Key semantics:

- `working_dir` — expanded (`~` supported) and handed to every agent working
  this project. Under the sandbox, this exact directory becomes the
  container's `/work` mount: **the only host path an LLM agent can see or
  write**. It should be a **git repository** (see the version-control gate in
  SANDBOX-INTEGRATION.md; `scripts/ensure-git.sh` can enforce this
  fail-closed).
- `budget_usd` — a hard project gate. When the project's recorded spend
  reaches it, dispatch for this project stops (`BUDGET HOLD` in the
  governance log).
- `context_wiki` — the name of a Fossil wiki page whose content is injected
  into every prompt for this project (Part 3).
- `goals` — goal IDs; each has a `Goals/<id>` wiki page describing success
  criteria.

**2. Create the working directory as a git repo:**

```bash
mkdir -p ~/projects/paddockapp && cd ~/projects/paddockapp
git init
# bring in the real project files: clone, copy, or start fresh
```

**3. Seed the project's wiki pages** (from the workspace):

```bash
cd ~/my-company/workspace

printf 'Stack: Python 3.12, FastAPI\nDB: SQLite\nStyle: ruff clean, pytest green\n' \
  | fossil wiki commit "Projects/PaddockApp/Context"

cat << 'EOF' | fossil wiki commit "Goals/G002"
# G002: Paddock booking API v1

REST API for paddock bookings.
Success criteria:
- CRUD endpoints for bookings
- Auth via API key header
- pytest suite passes; ruff clean
EOF
```

**4. Assign agents.** In each agent's TOML, add the project code:

```toml
projects = ["myplugin", "paddockapp"]
```

An agent only picks up tickets whose `project` field matches one of its
entries.

**5. Create the first ticket:**

```bash
fossil ticket add \
  type=epic \
  title="Booking API: CRUD + auth" \
  goal_id=G002 \
  assignee=cto \
  project=paddockapp \
  status=open
```

**6. Verify before spending money:**

```bash
rexx ~/ralphclip/orchestrate.rex --preflight   # working_dir exists? runtimes ok?
rexx ~/ralphclip/orchestrate.rex --dry-run     # shows the dispatch plan, costs nothing
```

---

## Part 3 — How files and context reach an agent

There are exactly **seven channels**. Everything an agent knows arrives
through one of them — if information isn't in a channel, the agent does not
have it.

### Channel 1: the working directory (the files themselves)

Files reach agents by **being in the project's `working_dir`**. Agentic
runtimes (claude, mistral, grok) explore and edit them there. Under the
sandbox this is a hard boundary: the directory is mounted at `/work`, and
nothing else on the host exists from the container's point of view — not
`company.fossil`, not other projects, not your home directory.

So "give the agent this spec PDF / dataset / legacy code" means: **put it in
the working_dir** (conventionally somewhere like `docs/` or `data/` inside
it), commit it to the project's git repo, and mention it in a ticket or the
context page so the agent knows to look:

```bash
cd ~/projects/paddockapp
mkdir -p docs && cp ~/Downloads/booking-spec.md docs/
git add docs/booking-spec.md && git commit -m "add booking spec"
```

```bash
fossil ticket add type=task project=paddockapp assignee=engineer status=open \
  title="Implement /bookings per docs/booking-spec.md (paths relative to project root)"
```

Text-only runtimes (`trinity`, `grok-api`, `fugu`) **cannot open files** —
they see only the prompt. For those agents, the relevant content must travel
in a prompt channel (context page, agent context, or the ticket itself), or a
prior agent's handoff.

### Channel 2: `allowed_paths` / `forbidden_paths` (soft scope)

Per-agent, in the agent TOML, relative to the working_dir:

```toml
allowed_paths   = ["src/", "tests/", "docs/"]
forbidden_paths = ["vendor/", ".git/", "config/production.php"]
```

These are injected into the prompt as explicit `SCOPE:` instructions. They
are **policy stated to the agent**, not enforcement — the hard boundary is
the `/work` mount (Channel 1). Use both: mount narrowly, scope narrowly.

### Channel 3: the project context wiki page

Whatever is on the page named by `context_wiki` is injected into **every
prompt for the project**, verbatim, under `Project context:`. This is the
right home for durable, project-wide facts: stack, conventions, architecture
decisions, "the spec lives at docs/booking-spec.md". Update it any time:

```bash
fossil wiki export "Projects/PaddockApp/Context" > /tmp/ctx.md
$EDITOR /tmp/ctx.md
fossil wiki commit "Projects/PaddockApp/Context" < /tmp/ctx.md
```

Keep it short — it's paid for in tokens on every single dispatch.

### Channel 4: the agent's `context` key

Per-agent standing instructions, in the agent TOML:

```toml
context = """
Namespace: Paddock\\Api.
Always write a failing test first.
"""
```

Injected into every prompt for that agent, on every project. Project facts
belong in Channel 3; *how this agent works* belongs here.

### Channel 5: the skill file

`skill = "implement-python"` loads `workspace/skills/implement-python.md` as
the **head of the prompt** — the role playbook (method, output format, the
`<promise>COMPLETE</promise>` protocol). See `skills/README.md` for the 24
shipped skills.

### Channel 6: the ticket itself (+ goal ancestry)

The ticket `title` becomes `Task: <task>…</task>` in the prompt, and the
goal chain rides along as `Goal ancestry:`. The `acceptance` custom field
carries acceptance criteria. **The ticket is the per-task channel** — put the
specific instruction and file references there, not in the context page.

### Channel 7: handoffs and learnings (automatic)

Two channels the orchestrator fills for you: when a ticket `depends` on
others, a digest of the dependencies' results is injected (handoff context);
and each agent's `AgentLearnings/<agent>` wiki page is appended when
non-empty. You curate learnings; handoffs are automatic.

### Putting it together — what a prompt actually looks like

For a dispatch, the orchestrator concatenates, in order: skill file → `Role:`
→ `Goal ancestry:` → `Task: <title>` → agent `context` → `Project context:`
(the wiki page) → `Learnings:` → handoff digest → `SCOPE:` lines → the
COMPLETE-promise instruction. The agent then wakes up inside `/work` with
exactly the project's files. That's the whole information surface.

---

## Part 4 — Recipes

**"The agent needs a large reference document."**
Agentic runtime: put it in the working_dir, reference its path in the ticket.
Text-only runtime: don't paste 40 pages into `context_wiki` — either give the
task to an agentic runtime, or have a cheap agent produce a summary into the
context page first.

**"Two projects must never see each other."**
They already can't, if their `working_dir`s are separate directories: each
dispatch mounts only its own project's dir. Never nest one project's dir
inside another's.

**"The agent keeps touching generated files."**
Add the path to `forbidden_paths` *and* mention why in the agent `context`
("`dist/` is generated — edit `src/`"). Stated policy plus a reason sticks
better than policy alone.

**"I want a human checkpoint before anything client-facing."**
That's governance, not context: add the ticket type to
`[governance] require_approval` in company.toml; the ticket parks as
`awaiting-approval` until a human acts.

**"How do I check what the agent actually received?"**
`--dry-run` prints the dispatch plan; run records land under `runs/` (and
under `artifacts/` if you enabled the output recorder). The governance log
(`GovernanceLog` wiki page) records every dispatch decision.

---

## Quick checklist for every new project

- [ ] `[projects.<code>]` block in company.toml (budget, working_dir, context_wiki, goals)
- [ ] working_dir exists and is a **git repo**
- [ ] `Projects/<Name>/Context` wiki page written (short!)
- [ ] `Goals/<id>` wiki page with success criteria
- [ ] agents assigned via `projects = [...]`
- [ ] reference files committed inside the working_dir, paths mentioned in tickets
- [ ] first epic ticket created with `project=<code>`
- [ ] `--preflight` clean, `--dry-run` plan looks right
