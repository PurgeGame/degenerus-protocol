#!/usr/bin/env bash
# One command: everything a break needs. Run it from the repository, then:
#   python3 bounty/check.py bounty/breaks/Template.sol
set -euo pipefail
cd "$(dirname "$0")/.."
FOUNDRY=nightly-c07d504b4ae67754584f4e05ff0c547a43c50f7b
for tool in git node npm python3; do command -v "$tool" >/dev/null || { echo "install $tool first"; exit 1; }; done
if ! command -v forge >/dev/null; then echo "install Foundry first: https://getfoundry.sh, then: foundryup --install $FOUNDRY"; exit 1; fi
forge --version | grep -q "${FOUNDRY#nightly-}" || echo "note: the checker on GitHub uses Foundry $FOUNDRY. Yours: $(forge --version | head -1)"
git submodule update --init --recursive
[ -d node_modules ] || npm ci --ignore-scripts
PROFILE=glamsterdam node scripts/select-profile.js
echo "Ready. The first check compiles everything: a few minutes and about 5 GB of memory."
