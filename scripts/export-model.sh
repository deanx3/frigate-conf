#!/usr/bin/env bash
# Builds the YOLOv9 ONNX detector model that config.yml points at.
#
# Frigate ships no model for the ONNX/TensorRT detector, so this has to be
# exported once. It runs entirely in a throwaway Docker build — nothing is
# installed on the host. Takes a few minutes and ~4GB of temporary layers.
#
# Usage:
#   ./scripts/export-model.sh              # yolov9-t at 320x320 (default)
#   MODEL_SIZE=s IMG_SIZE=320 ./scripts/export-model.sh
#
# Sizes: t (tiny), s, m, c, e — larger is more accurate and slower.
# An RTX 3050 handles s/320 comfortably for a handful of cameras; t/320 is
# the safe starting point.
set -euo pipefail

MODEL_SIZE="${MODEL_SIZE:-t}"
IMG_SIZE="${IMG_SIZE:-320}"

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out="$root/config/model_cache"
final="$out/yolov9-${MODEL_SIZE}-${IMG_SIZE}.onnx"

if [[ -f "$final" ]]; then
  echo "==> $final already exists. Delete it to rebuild."
  exit 0
fi

mkdir -p "$out"
echo "==> Exporting yolov9-${MODEL_SIZE} at ${IMG_SIZE}x${IMG_SIZE}"
echo "    This runs the upstream export recipe from the Frigate docs."

# --output writes the built artifact straight to the host; the intermediate
# build stage is discarded.
docker build "$out" \
  --build-arg MODEL_SIZE="${MODEL_SIZE}" \
  --build-arg IMG_SIZE="${IMG_SIZE}" \
  --output "$out" -f- <<'EOF'
FROM python:3.11 AS build
RUN apt-get update && apt-get install --no-install-recommends -y cmake libgl1 && rm -rf /var/lib/apt/lists/*
COPY --from=ghcr.io/astral-sh/uv:0.10.4 /uv /bin/
WORKDIR /yolov9
ADD https://github.com/WongKinYiu/yolov9.git .
RUN uv pip install --system -r requirements.txt
RUN uv pip install --system onnx==1.18.0 onnxruntime onnx-simplifier==0.4.* onnxscript
ARG MODEL_SIZE
ARG IMG_SIZE
ADD https://github.com/WongKinYiu/yolov9/releases/download/v0.1/yolov9-${MODEL_SIZE}-converted.pt yolov9-${MODEL_SIZE}.pt
RUN sed -i "s/ckpt = torch.load(attempt_download(w), map_location='cpu')/ckpt = torch.load(attempt_download(w), map_location='cpu', weights_only=False)/g" models/experimental.py
RUN python3 export.py --weights ./yolov9-${MODEL_SIZE}.pt --imgsz ${IMG_SIZE} --simplify --include onnx
FROM scratch
ARG MODEL_SIZE
ARG IMG_SIZE
COPY --from=build /yolov9/yolov9-${MODEL_SIZE}.onnx /yolov9-${MODEL_SIZE}-${IMG_SIZE}.onnx
EOF

if [[ ! -f "$final" ]]; then
  echo "!! Export finished but $final is missing. Check the build output above." >&2
  exit 1
fi

echo "==> Wrote $final ($(du -h "$final" | cut -f1))"
echo
echo "Make sure config/config.yml matches:"
echo "  model:"
echo "    path: /config/model_cache/yolov9-${MODEL_SIZE}-${IMG_SIZE}.onnx"
echo "    width: ${IMG_SIZE}"
echo "    height: ${IMG_SIZE}"
echo
echo "First Frigate startup after this will be slow (2-5 min) while TensorRT"
echo "compiles the model for your GPU. That result is cached in config/."
