# Runtime: zerostack (`zerostack`, `zerostack-local`)

[zerostack](https://github.com/gi-dellav/zerostack) is a minimal coding agent:
a single ~9MB static Rust binary (GPL-3, invoked as a separate process — mere
aggregation, nothing links) with its own file/bash/grep tools. It is
**agentic**: it edits `/work` like the claude/mistral/grok lanes. Two runtimes:

- **`zerostack`** — cloud provider (OpenRouter by default), `standard` profile.
- **`zerostack-local`** — **the fully offline lane**: Ollama running as
  `rc-ollama` on the `egress-local` internal network. No API key, no internet
  route from the agent container at all, zero per-token cost. This is
  RalphClip's first genuinely local LLM dispatch path.

## Verified facts (v1.7.1, verified live in the build environment)

Everything below was proven by running the release binary against a mock
OpenAI-compatible server and reading the v1.7.1 source — not assumed:

| Fact | Verified result |
|------|-----------------|
| Binary | static musl release runs on the Ubuntu 24 base image; pinned by sha256 in `Containerfile.zerostack` |
| `-p` one-shot | model text **alone** on stdout; reasoning/diagnostics on stderr — matches the adapter contract exactly |
| Exit codes | 0 on success; 1 on provider error (after 3 automatic retries); 1 fail-closed when the key env is missing |
| `--pure-stdout` | adds tool-call lines to stdout — deliberately NOT used |
| Config | TOML at `$ZS_CONFIG_DIR/config.toml` (tmpfs in-container); custom providers carry `base_url` |
| Built-in MCP | ships Exa + context7 MCP on by default — disabled via config by agent-entry (egress would block them anyway, noisily) |
| Ollama | first-class provider, **no key required** (explicit code path); base URL set via custom provider → `http://rc-ollama:11434` |
| Headless `--loop` | iterates to `--loop-max` **regardless of task completion** (no self-termination) and always exits 0 |
| Proxy | honors `HTTP(S)_PROXY` env — cloud lane traffic goes through the tinyproxy allowlist like every other runtime |

## Which lane, which dispatch mode

**One-shot `-p` is the default and the right one.** RalphClip's worker already
iterates each ticket (that *is* the outer Ralph loop), so zerostack's own
experimental loop is redundant in normal use — and given its verified
semantics (runs to loop-max, exit code carries no success signal), enabling it
means paying for iterations after the task is done. If you want it anyway for
a long-horizon ticket, set on the agent's dispatch env: `RC_ZS_LOOP_MAX`
(keep it small) and optionally `RC_ZS_LOOP_RUN` (a validation command run
inside `/work` each iteration). The `<promise>COMPLETE</promise>` in stdout
remains the only success signal either way.

Cost: the CLI prints no usage in `-p` mode, so the cloud lane's tokens are
**estimated from the prompt and output word counts** and priced from
`[cost_per_million_tokens]` in company.toml — key a rate by your model name
(the built-in 0.50/2.00 is a placeholder). Tool-call turns are invisible to
this estimate, so it undercounts: treat the Budget page as approximate for
these agents. The local lane reports a genuine $0.

## Setup

Cloud lane: nothing beyond the normal `setup-sandbox.sh` (image is built
there, hash-verified) and an OpenRouter key (scoped file or
`OPENROUTER_API_KEY`).

Local lane, once:

```bash
cd sandbox
./setup-local-llm.sh llama3.1        # or any Ollama model(s)
./verify-sandbox.sh                  # now includes the local-lane tests
```

That creates `egress-local` (an `--internal` network — no internet route) and
`rc-ollama` dual-homed onto it plus the uplink, exactly mirroring the
tinyproxy pattern: the ollama server can pull models; agents joined to
`egress-local` can reach **only** `rc-ollama:11434` and nothing else on
Earth. Model weights persist in the `rc-ollama-models` volume. After a
reboot, re-run `setup-local-llm.sh` (idempotent) to restart the container.

## Example agents

```toml
# agents/coder-zs.toml — cloud lane
role = "Engineer: implements stories (zerostack via OpenRouter)"
runtime = "zerostack"
model = "deepseek/deepseek-v4-flash"   # any OpenRouter model id
budget_usd = 5.00
skill = "implement"
projects = ["myproject"]
allowed_paths = ["src/", "tests/"]
forbidden_paths = [".git/"]
```

```toml
# agents/coder-local.toml — offline lane: no key, no internet, $0
role = "Engineer: implements small stories fully locally"
runtime = "zerostack-local"
model = "llama3.1"                     # must be pulled into rc-ollama
budget_usd = 0.00
skill = "implement"
projects = ["myproject"]
allowed_paths = ["src/", "tests/"]
forbidden_paths = [".git/"]
```

Smoke test the local lane by hand:

```bash
echo 'Create hello.txt containing the word hello, then output <promise>COMPLETE</promise>.' > /dev/shm/t.prompt
mkdir -p /tmp/zslocal && git -C /tmp/zslocal init -q
sandbox/sandbox-run.sh coder-local zerostack-local ralphclip-agent:zerostack /tmp/zslocal /dev/shm/t.prompt local
cat /tmp/zslocal/hello.txt
```

## Honest caveats

- **Young project.** One primary contributor, fast-moving (v1.0.1 → v1.7.1 in
  weeks), loop mode marked experimental upstream. The pin + hash in the
  Containerfile is your stability guarantee; upgrade deliberately, re-running
  the contract checks above (stdout purity, exit codes) before trusting a new
  version.
- **`--yolo` is by design.** Its interactive permission system assumes a human
  present; in RalphClip the container is the permission boundary — same
  rationale as Grok's `--always-approve`.
- **Local-lane quality is model-bound.** llama3.1-class models are far below
  frontier CLIs for complex work. The offline lane shines for small, well-
  specified stories, bulk mechanical edits, draft passes gated by real
  lint/test scripts, and anything where data must not leave the machine.
- The ooRexx side of this integration (adapter, preflight) is read-verified
  only, per the standing convention; the binary's contract, config mechanism,
  and MCP disable were verified live.
