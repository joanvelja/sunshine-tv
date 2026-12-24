#!/usr/bin/env bash
# Double-click this file in Finder to install and sign Sunshine TV in /Applications.
set -euo pipefail
cd "$(dirname "$0")"
./scripts/install-sunshine-tv.sh "$@"
echo ""
read -r -p "Press Return to close this window..." _ || true
