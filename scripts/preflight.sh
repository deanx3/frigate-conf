#!/usr/bin/env bash
# Checks the host is ready before the first `docker compose up`.
# Read-only: this script inspects, it never changes anything.
set -uo pipefail

fail=0
warn=0
ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$1"; fail=$((fail+1)); }
note() { printf '  \033[33m!\033[0m %s\n' "$1"; warn=$((warn+1)); }
hdr()  { printf '\n\033[1m%s\033[0m\n' "$1"; }

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

hdr "Docker"
if command -v docker >/dev/null 2>&1; then
  ok "docker $(docker --version | awk '{print $3}' | tr -d ,)"
else
  bad "docker not installed"
fi
if docker compose version >/dev/null 2>&1; then
  ok "compose $(docker compose version --short)"
else
  bad "docker compose v2 plugin not installed"
fi

hdr "NVIDIA GPU"
if [[ -r /proc/driver/nvidia/version ]]; then
  kmod=$(awk '{print $8}' /proc/driver/nvidia/version)
  ok "kernel module loaded (${kmod})"
  if nvidia-smi -L >/dev/null 2>&1; then
    ok "nvidia-smi works: $(nvidia-smi -L | head -1)"
  else
    bad "nvidia-smi fails — userspace/kernel driver version mismatch."
    printf '      Loaded kernel module: %s\n' "${kmod}"
    printf '      Installed packages:\n'
    dpkg -l 2>/dev/null | awk '/nvidia-driver-[0-9]/ {printf "        %s %s\n", $2, $3}'
    printf '      Fix: keep ONE driver series, then reboot. e.g.\n'
    printf '        sudo apt purge -y "nvidia-*-575" && sudo apt autoremove -y && sudo reboot\n'
  fi
else
  bad "no NVIDIA kernel module — install the driver, or switch the detector to CPU"
fi

if command -v nvidia-ctk >/dev/null 2>&1; then
  ok "nvidia-container-toolkit installed"
else
  bad "nvidia-container-toolkit NOT installed — the container cannot see the GPU."
  printf '      Install (Ubuntu):\n'
  printf '        curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \\\n'
  printf '          | sudo gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg\n'
  printf '        curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \\\n'
  printf '          | sed "s#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g" \\\n'
  printf '          | sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list\n'
  printf '        sudo apt update && sudo apt install -y nvidia-container-toolkit\n'
  printf '        sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker\n'
fi

if docker info 2>/dev/null | grep -q 'Runtimes:.*nvidia'; then
  ok "docker has the nvidia runtime registered"
else
  bad "docker does not list an 'nvidia' runtime — run: sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker"
fi

hdr "Files and permissions"
if [[ -f "$root/.env" ]]; then
  mode=$(stat -c '%a' "$root/.env")
  if [[ "$mode" == "600" ]]; then
    ok ".env exists and is mode 600"
  else
    bad ".env is mode ${mode} — camera passwords are readable by other users. Fix: chmod 600 .env"
  fi
  # Only active (uncommented) assignments — commented-out template lines are fine.
  if grep -E '^[A-Z_]+=.*replace-me' "$root/.env" >/dev/null; then
    bad ".env still has a placeholder password on an active line:"
    grep -nE '^[A-Z_]+=.*replace-me' "$root/.env" | sed 's/^/        /'
  else
    ok ".env has no placeholder passwords"
  fi
  addr=$(grep -E '^FRIGATE_BIND_ADDR=' "$root/.env" | cut -d= -f2)
  case "$addr" in
    0.0.0.0|"") bad "FRIGATE_BIND_ADDR=${addr:-<unset>} publishes the UI on EVERY interface. Set it to one LAN IP." ;;
    127.0.0.1)  note "FRIGATE_BIND_ADDR=127.0.0.1 — UI reachable only from this machine" ;;
    *)          ok "FRIGATE_BIND_ADDR=${addr}" ;;
  esac
else
  bad ".env missing — run scripts/bootstrap.sh"
fi

if grep -q 'REPLACE-ME' "$root/config/config.yml" 2>/dev/null; then
  bad "config/config.yml still has REPLACE-ME placeholders (camera URLs / resolutions)"
else
  ok "no REPLACE-ME placeholders left in config.yml"
fi

model=$(grep -E '^\s+path: /config/model_cache/' "$root/config/config.yml" | awk '{print $2}')
if [[ -n "$model" && -f "$root/config/${model#/config/}" ]]; then
  ok "detector model present: ${model}"
else
  bad "detector model ${model:-?} not found — run scripts/export-model.sh"
fi

hdr "Storage"
avail=$(df -BG --output=avail "$root" 2>/dev/null | tail -1 | tr -dc '0-9')
if [[ -n "$avail" ]]; then
  if (( avail < 50 )); then
    bad "only ${avail}GB free — recordings will fill this fast"
  else
    ok "${avail}GB free for recordings"
  fi
fi

hdr "Network exposure"
if command -v ss >/dev/null 2>&1 && ss -lntp 2>/dev/null | grep -q ':5000 '; then
  bad "something is listening on host port 5000 — Frigate's port 5000 is UNAUTHENTICATED and must never be published"
else
  ok "host port 5000 not published"
fi
if ip route get 1.1.1.1 2>/dev/null | grep -q 'dev wl'; then
  note "this host reaches the network over Wi-Fi — fine for a couple of cameras, but wired is far more reliable for 24/7 recording"
fi

printf '\n'
if (( fail > 0 )); then
  printf '\033[31m%d blocking issue(s), %d warning(s).\033[0m Fix the ✗ items before starting.\n' "$fail" "$warn"
  exit 1
fi
printf '\033[32mReady.\033[0m %d warning(s). Start with: docker compose up -d\n' "$warn"
