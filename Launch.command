#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Existing runtime/model are reused; this script does not download anything.
bash "$PROJECT_DIR/scripts/build-local.sh" --open
