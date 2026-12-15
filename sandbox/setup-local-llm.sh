#!/usr/bin/env bash
# setup-local-llm.sh — provision the LOCAL LLM lane: a fully offline dispatch
# path with ZERO internet egress, no API key, and no per-token spend.
#
# Architecture (mirrors the egress-proxy pattern exactly):
#   egress-local   : --internal podman network — containers on it have NO
#                    route to the internet at all
#   rc-ollama      : the Ollama server, dual-homed on egress-local (where
#                    agents reach it at http://rc-ollama:11434) AND on
#                    egress-uplink (so IT can pull models); agents never
#                    share the uplink side, so the agent's world is: /work,
#                    rc-ollama, nothing else.
#
# Usage:
#   ./setup-local-llm.sh [model ...]      # default model: llama3.1
#   ./setup-local-llm.sh --pull <model>   # pull another model later
#
# Idempotent: safe to re-run. Model weights persist in the rc-ollama-models
# volume across restarts and reboots. rc-ollama is created --restart=always,
# which under rootless podman needs the podman-restart user service; without
# it, re-run this script after a reboot. A stopped rc-ollama is caught by
# --preflight and fails the dispatch closed.
set -euo pipefail
cd "$(dirname "$0")"

# Pinned release (not :latest); override or bump deliberately.
OLLAMA_IMAGE=${RALPHCLIP_OLLAMA_IMAGE:-docker.io/ollama/ollama:0.40.22}
MODELS=("$@")
if [[ ${#MODELS[@]} -eq 0 ]]; then MODELS=(llama3.1); fi
if [[ "${1:-}" == "--pull" ]]; then shift; MODELS=("$@"); fi

command -v podman >/dev/null || { echo "podman not found" >&2; exit 1; }

# 1. internal network for the local lane (agents join THIS network only)
podman network exists egress-local || podman network create --internal egress-local
echo "network egress-local: ok (internal — no internet route)"

# 2. uplink must exist (created by setup-sandbox.sh); ollama needs it to pull
podman network exists egress-uplink || { echo "egress-uplink missing — run ./setup-sandbox.sh first" >&2; exit 1; }

# 3. the ollama server, dual-homed like the tinyproxy containers
if ! podman container exists rc-ollama; then
  podman volume exists rc-ollama-models || podman volume create rc-ollama-models >/dev/null
  podman run -d --name rc-ollama --restart=always \
    --network egress-local \
    --volume rc-ollama-models:/root/.ollama \
    --memory "${RALPHCLIP_OLLAMA_MEM:-8g}" \
    "$OLLAMA_IMAGE" >/dev/null
  podman network connect egress-uplink rc-ollama
  echo "rc-ollama: started (egress-local + egress-uplink)"
else
  podman start rc-ollama >/dev/null 2>&1 || true
  echo "rc-ollama: already present"
fi

# 4. wait until the API answers, then pull models (exec inside — the host
#    needs no route to it; that's the point)
for i in $(seq 1 30); do
  podman exec rc-ollama ollama list >/dev/null 2>&1 && break
  sleep 1
  [[ $i -eq 30 ]] && { echo "rc-ollama did not become ready" >&2; exit 1; }
done
for m in "${MODELS[@]}"; do
  echo "pulling model: $m (this can take a while)"
  podman exec rc-ollama ollama pull "$m"
done

# 5. build the runtime image if missing
podman image exists ralphclip-agent:zerostack || \
  podman build -t ralphclip-agent:zerostack -f images/Containerfile.zerostack images/

cat << EOF

Local LLM lane ready.
  Agents:   runtime = "zerostack-local"   model = "<one of: ${MODELS[*]}>"
  Profile:  local (automatic) — internal network, no proxy, no key, no internet
  Verify:   ./verify-sandbox.sh   (includes the local-lane isolation test)
  Models:   podman exec rc-ollama ollama list
  Add one:  ./setup-local-llm.sh --pull <model>
EOF
