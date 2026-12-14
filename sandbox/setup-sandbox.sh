#!/usr/bin/env bash
# setup-sandbox.sh — one-time host setup for the RalphClip Podman sandbox.
# Idempotent: safe to re-run. Targets Ubuntu 24.04 + rootless Podman.
set -euo pipefail
cd "$(dirname "$0")"

LOG_ROOT="${RALPHCLIP_LOGS:-$HOME/.ralphclip/logs}"
SECRETS_DIR="${RALPHCLIP_SECRETS:-$HOME/.ralphclip/secrets}"

say(){ printf '\n=== %s ===\n' "$*"; }

# ---------------------------------------------------------------------------
say "Preflight"
command -v podman >/dev/null || { echo "podman not installed. Run: sudo apt install -y podman"; exit 1; }
echo "podman: $(podman --version)"

# rootless cgroup v2 delegation check (so --memory/--cpus/--pids-limit work)
if podman info --format '{{.Host.CgroupsVersion}}' 2>/dev/null | grep -q v2; then
  echo "cgroups: v2 OK"
else
  echo "WARNING: cgroups v2 not detected; rootless resource limits may not apply."
fi
ctrl="$(cat /sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/cgroup.controllers 2>/dev/null || true)"
if ! grep -qw cpu <<<"$ctrl"; then
  cat <<'EOF'
WARNING: the 'cpu' cgroup controller is not delegated to your user, so --cpus may fail.
Fix (then reboot or `systemctl --user daemon-reexec`):
  sudo mkdir -p /etc/systemd/system/user@.service.d
  printf '[Service]\nDelegate=cpu cpuset io memory pids\n' | sudo tee /etc/systemd/system/user@.service.d/delegate.conf
  sudo systemctl daemon-reload
EOF
fi

# ---------------------------------------------------------------------------
say "Scaffolding host dirs"
mkdir -p "$SECRETS_DIR" "$LOG_ROOT"/egress-{standard,strict,research}
chmod 700 "$SECRETS_DIR"
echo "secrets: $SECRETS_DIR   logs: $LOG_ROOT"

# ---------------------------------------------------------------------------
say "Building images"
podman build -t ralphclip-agent:base  -f images/Containerfile.base  images/
podman build -t ralphclip-agent:gemini -f images/Containerfile.gemini images/   # research runtime
podman build -t ralphclip-agent:claude -f images/Containerfile.claude images/
podman build -t ralphclip-agent:grok  -f images/Containerfile.grok  images/   # official Grok Build CLI
podman build -t ralphclip-agent:grok-api -f images/Containerfile.grok-api images/  # xAI HTTP API (curl+jq)
podman build -t ralphclip-agent:fugu  -f images/Containerfile.fugu  images/   # Sakana Fugu HTTP API (curl+jq)
podman build -t ralphclip-agent:zerostack -f images/Containerfile.zerostack images/  # zerostack (static Rust binary, hash-pinned)
podman build -t ralphclip-agent:trinity -f images/Containerfile.trinity images/   # OpenRouter via curl+jq
# Mistral image is a placeholder — uncomment once the Vibe CLI install is filled in:
# podman build -t ralphclip-agent:mistral -f images/Containerfile.mistral images/
# Derived example image (data analyst = claude + python stack):
# podman build -t ralphclip-agent:analyst -f images/Containerfile.analyst images/
podman build -t ralphclip-proxy:latest -f images/Containerfile.proxy images/

# ---------------------------------------------------------------------------
say "Networks"
podman network exists egress-uplink   || podman network create egress-uplink              # outbound NAT
for n in standard strict research; do
  podman network exists "egress-$n"   || podman network create --internal "egress-$n"     # NO direct outbound
done

# ---------------------------------------------------------------------------
say "Egress proxies (one per profile = one allowlist per profile)"
start_proxy() {
  local profile=$1 conf=$2 filter=${3:-}
  local name="egress-proxy-$profile"
  podman rm -f "$name" >/dev/null 2>&1 || true
  local vols=( -v "$PWD/egress/$conf:/etc/tinyproxy/tinyproxy.conf:ro"
               -v "$LOG_ROOT/egress-$profile:/var/log/tinyproxy:rw" )
  [[ -n $filter ]] && vols+=( -v "$PWD/egress/$filter:/etc/tinyproxy/filter:ro" )
  podman run -d --name "$name" --restart=always --network "egress-$profile" "${vols[@]}" ralphclip-proxy:latest
  podman network connect egress-uplink "$name"   # give the proxy (only) a route out
  echo "  started $name"
}
start_proxy standard tinyproxy-filter.conf   standard.allow
start_proxy strict   tinyproxy-filter.conf   strict.allow
start_proxy research tinyproxy-research.conf            # open + logged

# ---------------------------------------------------------------------------
say "Done"
cat <<EOF
Next:
  1. Drop a scoped key per agent in $SECRETS_DIR/<agent>.env  (chmod 600), e.g.
       cp secrets/researcher.env.example $SECRETS_DIR/researcher.env  && edit it
  2. Optionally add a [sandbox] block to an agent TOML to override the
     runtime-default profile/image (see agents/*.toml.example). Sandboxing
     is on by default for all LLM runtimes — no block needed.
  3. Prove the isolation invariants:
       ./verify-sandbox.sh
  4. Smoke test a dispatch through the launcher:
       echo 'Say hello and print your cost.' > /dev/shm/t.prompt
       mkdir -p /tmp/researchspace
       ./sandbox-run.sh researcher gemini ralphclip-agent:gemini /tmp/researchspace /dev/shm/t.prompt research
  Audit egress anytime:  tail -f $LOG_ROOT/egress-research/tinyproxy.log
EOF
