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
# base and proxy are REQUIRED (every runtime image and the egress layer
# depend on them). Runtime images are independent: one failed build (a CLI
# installer that moved, a registry hiccup) must not stop the others, the
# networks or the proxies from being set up.
FAILED_IMAGES=()
build_runtime() {   # build_runtime <tag> <Containerfile>
  if podman build -t "ralphclip-agent:$1" -f "images/$2" images/; then
    echo "  built ralphclip-agent:$1"
  else
    echo "WARNING: build of ralphclip-agent:$1 FAILED — agents using it will fail closed until it is rebuilt." >&2
    FAILED_IMAGES+=("$1")
  fi
}
podman build -t ralphclip-agent:base  -f images/Containerfile.base  images/
build_runtime gemini    Containerfile.gemini      # research runtime
build_runtime claude    Containerfile.claude
build_runtime grok      Containerfile.grok        # Grok Build CLI — EXPERIMENTAL: unpinned installer; prefer grok-api
build_runtime grok-api  Containerfile.grok-api    # xAI HTTP API (curl+jq)
build_runtime fugu      Containerfile.fugu        # Sakana Fugu HTTP API (curl+jq)
build_runtime zerostack Containerfile.zerostack   # zerostack (static Rust binary, hash-pinned)
build_runtime trinity   Containerfile.trinity     # OpenRouter via curl+jq
build_runtime mistral   Containerfile.mistral     # Mistral Vibe (PyPI wheel, hash-pinned)
# Derived example image (data analyst = claude + python stack):
# build_runtime analyst Containerfile.analyst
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
if [[ ${#FAILED_IMAGES[@]} -gt 0 ]]; then
  echo "WARNING: these runtime images did NOT build: ${FAILED_IMAGES[*]}"
  echo "         Everything else is set up. Fix the Containerfile and re-run this script."
  echo
fi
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
