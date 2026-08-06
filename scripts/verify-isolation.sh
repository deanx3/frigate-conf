#!/usr/bin/env bash
# Confirms camera isolation did what you wanted:
#   - Frigate can still reach the camera (local reachability + a live RTSP read)
#   - the camera cannot route off the local subnet
#
# Usage:
#   ./scripts/verify-isolation.sh                 # uses CAM_IP below
#   ./scripts/verify-isolation.sh 192.168.1.253
set -uo pipefail

CAM_IP="${1:-192.168.1.253}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$1"; }
note() { printf '  \033[33m!\033[0m %s\n' "$1"; }
hdr()  { printf '\n\033[1m%s\033[0m\n' "$1"; }

[[ -f "$root/.env" ]] && { set -a; . "$root/.env"; set +a; }
CODE="${FRIGATE_RTSP_PASSWORD:-}"

hdr "Camera still reachable from this host (must all pass)"
if ping -c2 -W2 "$CAM_IP" >/dev/null 2>&1; then
  ok "responds to ping"
else
  bad "no ping response — isolation went too far, Frigate cannot see it"
fi

if timeout 3 bash -c "echo > /dev/tcp/${CAM_IP}/554" 2>/dev/null; then
  ok "RTSP port 554 open"
else
  bad "RTSP port 554 closed — re-enable RTSP in EZVIZ Studio"
fi

if [[ -n "$CODE" ]] && command -v ffprobe >/dev/null 2>&1; then
  for ch in 101 102; do
    res=$(timeout 15 ffprobe -v error -rtsp_transport tcp -select_streams v:0 \
            -show_entries stream=width,height -of csv=p=0:s=x \
            "rtsp://admin:${CODE}@${CAM_IP}:554/Streaming/Channels/${ch}" 2>/dev/null)
    if [[ -n "$res" ]]; then
      ok "stream /Streaming/Channels/${ch} live at ${res}"
    else
      bad "stream /Streaming/Channels/${ch} not readable"
    fi
  done
else
  note "skipped live stream read (no FRIGATE_RTSP_PASSWORD in .env, or ffprobe missing)"
fi

hdr "Camera's route off-subnet (should be blocked)"
# The camera's own routing table is not visible from here. What IS visible is
# whether the router still holds an ARP entry for it and whether the camera
# answers on its EZVIZ cloud ports — neither is proof on its own, so the
# authoritative check is the app test described below.
gw=$(ip route | awk '/^default/ {print $3; exit}')
echo "  default gateway on this host: ${gw:-unknown}"

cloudports=""
for p in 8000 8443 9010 9020; do
  timeout 1 bash -c "echo > /dev/tcp/${CAM_IP}/${p}" 2>/dev/null && cloudports+="${p} "
done
if [[ -n "$cloudports" ]]; then
  note "EZVIZ service ports still listening locally: ${cloudports}"
  echo "      That is expected and harmless — they listen on the LAN regardless."
  echo "      What matters is whether the camera can REACH ezviz servers, which"
  echo "      cannot be observed from this host."
fi

hdr "Authoritative isolation test — do this manually"
cat <<'MSG'
  Open the EZVIZ app on your phone, on mobile data (not your home Wi-Fi).

    Camera shows OFFLINE  -> isolated correctly. It can no longer reach
                             EZVIZ servers. This is the result you want.
    Camera shows LIVE     -> NOT isolated. It is still reaching the internet.
                             Re-check the gateway setting in EZVIZ Studio and
                             the router block.

  Give it 2-3 minutes after the change before trusting the result — the app
  caches the last known state for a while.
MSG

hdr "Summary"
echo "  Isolation is correct when BOTH are true:"
echo "    - every check in the first section passed"
echo "    - the EZVIZ app shows the camera OFFLINE over mobile data"
