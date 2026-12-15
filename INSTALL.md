# Installation

Get RalphClip's prerequisites installed and verified before doing anything else.

## 1. Fossil SCM

Single binary. No dependencies.

**Linux (Debian/Ubuntu):**
```bash
sudo apt install fossil
```

**Linux (from binary):**
```bash
wget https://fossil-scm.org/home/uv/fossil-linux-x64.tar.gz
tar xzf fossil-linux-x64.tar.gz
sudo mv fossil /usr/local/bin/
```

**macOS:**
```bash
brew install fossil
```

**Verify:**
```bash
fossil version
# Should show: This is fossil version 2.x ...
```

## 2. ooRexx

**Linux (Debian/Ubuntu):**
```bash
# From SourceForge or the ooRexx PPA
sudo apt install oorexx
```

**Linux (from source):**
```bash
wget https://sourceforge.net/projects/oorexx/files/oorexx/5.0.0/ooRexx-5.0.0-src.tar.gz
tar xzf ooRexx-5.0.0-src.tar.gz
cd ooRexx-5.0.0-src
mkdir build && cd build
cmake ..
make -j$(nproc)
sudo make install
```

**macOS:**
```bash
brew install oorexx
```

**Verify:**
```bash
rexx -v
# Should show version info
# Quick test:
rexx -e 'say "ooRexx works"'
```

## 3. AI Runtimes (at least one)

You need at least one AI CLI agent. Install as many as you want — RalphClip uses whichever you configure per agent.

### Claude Code (Anthropic)
```bash
npm install -g @anthropic-ai/claude-code
claude --version
# Log in on first use
```

### Mistral Vibe
```bash
# Nothing to install on the host: Vibe runs inside the sandbox image
# (ralphclip-agent:mistral, pinned to v3.2.3 and hash-verified), built by
# sandbox/setup-sandbox.sh. Provide the key as a scoped file
# ~/.ralphclip/secrets/<agent>.env containing MISTRAL_API_KEY=..., or export
# MISTRAL_API_KEY. The agent's `model` is passed as Vibe's --model alias
# (e.g. devstral-2).
```

### Gemini CLI (Google)
```bash
npx @google/gemini-cli
# Or install globally:
npm install -g @google/gemini-cli
gemini --version
# Log in with Google account for free tier (1,000 requests/day)
```

### Trinity (Arcee AI) — via OpenRouter
```bash
# No CLI binary needed — Trinity is accessed via OpenRouter API.
# Sign up at https://openrouter.ai/ and get an API key.
export OPENROUTER_API_KEY="your-key-here"

# Test it works:
curl -s https://openrouter.ai/api/v1/chat/completions \
  -H "Authorization: Bearer $OPENROUTER_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"model":"arcee-ai/trinity-mini","messages":[{"role":"user","content":"Hello"}],"max_tokens":50}' \
  | jq '.choices[0].message.content'
```

Available models:
- `trinity-mini` — 26B params, $0.045/$0.15 per M tokens. Fast, cheap.
- `trinity-large-thinking` — 400B params, ~$0.50/$0.90 per M tokens. Frontier reasoning.

Trinity weights are also available on Hugging Face (Apache 2.0) for self-hosting.

### Sakana Fugu — via the Sakana API
```bash
# No CLI binary needed — Fugu is accessed via the Sakana HTTP API.
# Create a key at https://console.sakana.ai (shown once — store it securely).
# NOT available in the EU/EEA, UK, or Switzerland at launch.
export SAKANA_API_KEY="your-key-here"

# Test it works:
curl -s https://api.sakana.ai/v1/chat/completions \
  -H "Authorization: Bearer $SAKANA_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"model":"fugu","messages":[{"role":"user","content":"Hello"}]}' \
  | jq '.choices[0].message.content'
```

Available models:
- `fugu` — latency-balanced default for everyday planning/review work.
- `fugu-ultra` — deep multi-step reasoning; slower and markedly more expensive
  (bills internal orchestration tokens — see docs/RUNTIME-FUGU.md before
  setting budgets).

### zerostack — and the fully local lane
```bash
# No host install needed: the pinned static binary is baked into the sandbox
# image (ralphclip-agent:zerostack) by sandbox/setup-sandbox.sh.
# Cloud lane: just set OPENROUTER_API_KEY (or a scoped per-agent key file).
# Offline lane (no key, no internet, no token cost):
cd sandbox && ./setup-local-llm.sh llama3.1
```
See docs/RUNTIME-ZEROSTACK.md.

## 4. Supporting Tools

These are optional but used by the example script agents:

```bash
# PHP projects (SomeBiz example)
composer require --dev squizlabs/php_codesniffer phpunit/phpunit

# General
sudo apt install jq curl bc   # likely already installed
```

## 5. Verify Everything

Run this to check all prerequisites at once:

```bash
echo "=== RalphClip Prerequisites ==="
echo ""

echo -n "fossil:     "
fossil version 2>/dev/null | head -1 || echo "NOT FOUND"

echo -n "rexx:       "
rexx -e 'say "OK"' 2>/dev/null || echo "NOT FOUND"

echo -n "claude:     "
claude --version 2>/dev/null || echo "not installed (optional)"

echo -n "vibe:       "
vibe --version 2>/dev/null || echo "not installed (optional)"

echo -n "gemini:     "
gemini --version 2>/dev/null || echo "not installed (optional)"

echo -n "trinity:    "
if [ -n "$OPENROUTER_API_KEY" ]; then echo "OpenRouter key set"; else echo "OPENROUTER_API_KEY not set (optional)"; fi

echo ""
echo "Need: fossil + rexx + at least one AI runtime"
```

## 6. Install RalphClip

There's nothing to compile or install. Just unpack and go:

```bash
tar xzf ralphclip.tar.gz
# Put it wherever you like:
mv ralphclip ~/ralphclip
# Or /opt/ralphclip, or anywhere on your system
```

No PATH changes needed — you reference the full path when running:

```bash
rexx ~/ralphclip/orchestrate.rex
bash ~/ralphclip/setup.sh
```

Or add it to PATH if you prefer:

```bash
export RALPHCLIP_HOME=~/ralphclip
export PATH="$RALPHCLIP_HOME:$PATH"
```

## 7. Next Steps

You're ready. Create your company and configure it:

```bash
mkdir ~/my-company && cd ~/my-company
bash ~/ralphclip/setup.sh                    # scaffold Fossil repo (always first)
cd workspace

# Then pick ONE of these to configure agents, skills, and budgets:
rexx ~/ralphclip/setup-wizard.rex            # interactive wizard (no AI needed)
# OR
bash ~/ralphclip/plan.sh                     # Claude-powered planning session

# Verify and run:
rexx ~/ralphclip/orchestrate.rex --preflight
rexx ~/ralphclip/orchestrate.rex --dry-run
rexx ~/ralphclip/orchestrate.rex
```

Later, add projects and agents without touching existing config:

```bash
rexx ~/ralphclip/add-project.rex             # add a new project
rexx ~/ralphclip/add-agent.rex               # add a new agent
```

New to the system? Follow [Getting Started](docs/GETTING-STARTED.md) for a
checkpointed path with verification tests and starter exercises, then the
[Tutorial](docs/TUTORIAL.md) for a full company walkthrough and the
[Project Guide](docs/PROJECT-GUIDE.md) for projects and file/context wiring.
