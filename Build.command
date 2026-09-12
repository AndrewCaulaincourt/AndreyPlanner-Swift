#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"
mkdir -p "$ROOT/Docs"
bash "$ROOT/Scripts/build.sh" --build-only 2>&1 | tee "$ROOT/Docs/build-last.log"
