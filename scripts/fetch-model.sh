#!/bin/sh
# Downloads Apple's Depth Anything V2 Small (Float16) Core ML model, Apache-2.0, into Models/.
# Used only by the model.yml workflow, which publishes the compiled model as a release asset the app downloads on demand.
set -e
cd "$(dirname "$0")/.."
BASE=https://huggingface.co/apple/coreml-depth-anything-v2-small/resolve/main
PKG=DepthAnythingV2SmallF16.mlpackage
if [ -f "Models/$PKG/Manifest.json" ]; then echo "model already present"; exit 0; fi
mkdir -p "Models/$PKG/Data/com.apple.CoreML/weights"
for f in Manifest.json Data/com.apple.CoreML/model.mlmodel Data/com.apple.CoreML/weights/weight.bin; do
  curl -fsSL --retry 3 -o "Models/$PKG/$f" "$BASE/$PKG/$f"
done
echo "model fetched"
