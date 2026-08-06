#!/usr/bin/env bash
# Resolves the current image tag to an immutable sha256 digest and rewrites
# docker-compose.yml to pin it.
#
# Why: a tag is a mutable pointer. If the registry account is ever compromised,
# or a tag is re-pushed, `docker compose pull` would silently fetch different
# code. A digest cannot be re-pointed.
#
# Re-run this deliberately whenever you upgrade Frigate.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
compose="$root/docker-compose.yml"

current=$(grep -oP '(?<=^    image: )\S+' "$compose")
repo_tag="${current%@*}"

echo "==> Resolving ${repo_tag}"
docker pull "$repo_tag" >/dev/null

digest=$(docker inspect --format '{{index .RepoDigests 0}}' "$repo_tag" | cut -d@ -f2)
[[ -n "$digest" ]] || { echo "!! could not resolve a digest" >&2; exit 1; }

sed -i "s|^    image: .*|    image: ${repo_tag}@${digest}|" "$compose"
echo "==> Pinned to:"
echo "    ${repo_tag}@${digest}"
echo
echo "Verify with: docker compose config | grep image:"
