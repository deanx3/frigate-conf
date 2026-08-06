#!/usr/bin/env bash
# Finds cameras on the LAN and works out which RTSP URL actually works.
#
# EZVIZ (and Hikvision-derived cameras generally) use several different RTSP
# path formats depending on model and firmware, and the docs rarely tell you
# which one you have. This just tries them all.
#
# Usage:
#   ./scripts/find-camera.sh                       # discover cameras on the LAN
#   ./scripts/find-camera.sh 192.168.1.50 ABCDEF   # probe one camera
#                                        ^ verification code from the sticker
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# ---------------------------------------------------------------------------
# Discovery mode
# ---------------------------------------------------------------------------
if [[ $# -eq 0 ]]; then
  iface=$(ip route get 1.1.1.1 2>/dev/null | grep -oP '(?<=dev )\S+')
  subnet=$(ip -4 -o addr show dev "$iface" | awk '{print $4}' | cut -d/ -f1 | cut -d. -f1-3)

  echo "==> Sweeping ${subnet}.0/24 on ${iface}"
  for i in $(seq 1 254); do (ping -c1 -W1 "${subnet}.${i}" >/dev/null 2>&1 &); done
  sleep 6

  echo "==> Devices with an open RTSP (554) or camera HTTP port:"
  found=0
  while read -r ip _; do
    [[ "$ip" =~ ^${subnet//./\\.}\. ]] || continue
    open=""
    for port in 554 80 8000 8899; do
      timeout 1 bash -c "echo > /dev/tcp/${ip}/${port}" 2>/dev/null && open+="${port} "
    done
    if [[ -n "$open" ]]; then
      mac=$(ip neigh show "$ip" 2>/dev/null | awk '{print $5}')
      printf '    %-16s ports: %-20s mac: %s\n' "$ip" "$open" "${mac:-?}"
      [[ "$open" == *554* ]] && found=1
    fi
  done < <(ip neigh show | grep -v FAILED | awk '{print $1}' | sort -t. -k4 -n -u)

  if [[ $found -eq 0 ]]; then
    echo "    (nothing with port 554 open)"
    echo
    echo "If your camera is powered but not listed:"
    echo "  - it is probably not joined to Wi-Fi yet — finish setup in the vendor app"
    echo "  - EZVIZ and most consumer cameras are 2.4GHz only, not 5GHz"
    echo "  - RTSP may be disabled in the app (look for 'Local RTSP' or 'RTSP')"
  fi
  echo
  echo "Then probe it:  $0 <camera-ip> <verification-code>"
  exit 0
fi

# ---------------------------------------------------------------------------
# Probe mode
# ---------------------------------------------------------------------------
ip="$1"
code="${2:-}"
user="${3:-admin}"

if [[ -z "$code" ]]; then
  echo "Usage: $0 <camera-ip> <verification-code> [username]" >&2
  echo "  The verification code is the 6 uppercase letters on the camera's" >&2
  echo "  sticker — for EZVIZ this is the RTSP password, NOT your app password." >&2
  exit 1
fi

command -v ffprobe >/dev/null 2>&1 || {
  echo "!! ffprobe not found. Install with: sudo apt install -y ffmpeg" >&2
  exit 1
}

# Ordered roughly by how likely each is to work on EZVIZ hardware.
paths=(
  "/H.264"
  "/Streaming/Channels/101"
  "/Streaming/Channels/102"
  "/h264/ch1/main/av_stream"
  "/h264/ch1/sub/av_stream"
  "/ch01/0"
  "/ch01/1"
  "/live/ch00_0"
  "/live/ch00_1"
  "/cam/realmonitor?channel=1&subtype=0"
  "/cam/realmonitor?channel=1&subtype=1"
  "/stream1"
  "/stream2"
  "/onvif1"
  "/onvif2"
  "/video1"
  "/11"
  "/12"
)

echo "==> Probing rtsp://${user}:<code>@${ip}:554 ..."
echo

works=()
for p in "${paths[@]}"; do
  url="rtsp://${user}:${code}@${ip}:554${p}"
  out=$(timeout 12 ffprobe -v error -rtsp_transport tcp \
          -select_streams v:0 -show_entries stream=width,height,codec_name,avg_frame_rate \
          -of default=nw=1:nk=1 "$url" 2>&1)
  if [[ $? -eq 0 && -n "$out" ]]; then
    codec=$(sed -n 1p <<<"$out"); w=$(sed -n 2p <<<"$out")
    h=$(sed -n 3p <<<"$out");     fr=$(sed -n 4p <<<"$out")
    printf '  \033[32m✓\033[0m %-42s %sx%s %s %s\n' "$p" "$w" "$h" "$codec" "$fr"
    works+=("${p}|${w}x${h}")
  else
    printf '  \033[90m·\033[0m %-42s\n' "$p"
  fi
done

echo
if [[ ${#works[@]} -eq 0 ]]; then
  cat <<'MSG'
No working RTSP path found. Most likely causes, in order:

  1. "Image Encryption" is still ON in the EZVIZ app. Turn it off — this is
     the most common cause. An encrypted stream cannot be decoded by ffmpeg.
  2. Wrong password. Use the 6-letter VERIFICATION CODE from the camera's
     sticker, not your EZVIZ account password.
  3. RTSP is disabled. Look for "Local RTSP" in the app's advanced settings.
  4. This model's firmware does not expose RTSP at all. Some recent EZVIZ
     firmware removed it. If so, the camera cannot be used with Frigate and
     the only fix is a different camera.
MSG
  exit 1
fi

echo "==> Working streams found. Highest resolution = main (record),"
echo "    lowest = sub (detect)."
echo
echo "    Put these in config/config.yml under go2rtc.streams, replacing the"
echo "    password with {FRIGATE_RTSP_PASSWORD} and setting that value in .env:"
echo
for w in "${works[@]}"; do
  p="${w%%|*}"; res="${w##*|}"
  echo "      # ${res}"
  echo "      rtsp://${user}:{FRIGATE_RTSP_PASSWORD}@${ip}:554${p}"
done
echo
echo "    Set detect.width/height to match the SUB stream resolution exactly."
