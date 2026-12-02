#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
printf 'LocalScribe: 初回セットアップとローカルリリース\n'
bash "$PROJECT_DIR/scripts/setup-runtime.sh"
bash "$PROJECT_DIR/scripts/build-local.sh" --open
