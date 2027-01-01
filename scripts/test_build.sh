#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "${ROOT_DIR}"

echo "[1/2] Building Debug PrismTestRunner..."
swift build --product PrismTestRunner --disable-sandbox --cache-path /tmp/swiftpm-cache --config-path /tmp/swiftpm-cfg --security-path /tmp/swiftpm-sec

echo "[2/2] Running full PrismTestRunner suite..."
"${ROOT_DIR}/.build/debug/PrismTestRunner" "$@"
