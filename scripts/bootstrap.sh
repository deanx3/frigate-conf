#!/usr/bin/env bash
# One-time setup: create .env with a strong generated RTSP password, create
# storage directories, and lock down file permissions.
#
# Safe to re-run: it will never overwrite an existing .env.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

if [[ -f .env ]]; then
  echo "==> .env already exists, leaving it alone."
else
  echo "==> Creating .env"
  cp .env.example .env

  # 32 bytes of kernel entropy, base64, symbol-free so it survives being
  # embedded in an RTSP URL without escaping.
  pw=$(head -c 32 /dev/urandom | base64 | tr -d '/+=' | head -c 32)
  sed -i "s|^FRIGATE_RTSP_PASSWORD=.*|FRIGATE_RTSP_PASSWORD=${pw}|" .env

  echo "    Generated a camera password. Set this SAME password on the"
  echo "    dedicated view-only account you create on each camera:"
  echo
  echo "      ${pw}"
  echo
fi

# Camera credentials live here. Nobody but the owner should be able to read it.
chmod 600 .env
echo "==> chmod 600 .env"

mkdir -p storage config/model_cache
chmod 700 storage config
echo "==> Created storage/ and config/ (mode 700)"

# Recorded video of the inside of your home. Not world-readable.
if [[ -f config/frigate.db ]]; then
  chmod 600 config/frigate.db*
  echo "==> chmod 600 config/frigate.db*"
fi

echo
echo "Next:"
echo "  1. Create a view-only user on each camera with the password above."
echo "  2. Edit config/config.yml — replace every REPLACE-ME."
echo "  3. Set FRIGATE_BIND_ADDR in .env to this machine's LAN IP."
echo "  4. ./scripts/export-model.sh      # builds the detector model"
echo "  5. ./scripts/preflight.sh         # verifies everything"
echo "  6. docker compose up -d"
