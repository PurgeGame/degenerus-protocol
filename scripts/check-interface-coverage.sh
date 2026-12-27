#!/usr/bin/env bash
# Interface coverage check.
#
# For every function declared in contracts/interfaces/, verifies a matching
# implementation (by 4-byte selector) exists on the target contract. Catches
# the class of bug where a function is declared in an interface but never
# implemented, causing silent staticcall reverts at the call site.
#
# Usage: scripts/check-interface-coverage.sh
# Exit code: 0 if all interface functions are implemented, 1 otherwise.

set -euo pipefail

cd "$(dirname "$0")/.."

RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[1;33m'
NC=$'\033[0m'

# Interface -> implementation mapping.
# Skipped (external protocols): IStETH (Lido), IVRFCoordinator (Chainlink).
# Generate targets from the selected deployment manifest. Preserve the fail-closed
# declaration census below so adding an interface still requires an explicit map.
mapfile -t MAPPINGS < <(node scripts/lib/interfaceMappings.js)
[[ ${#MAPPINGS[@]} -gt 0 ]] || { echo "No profile interface mappings" >&2; exit 1; }

# Fail closed when a new interface has not been assigned an implementation. The two
# external dependencies have no production implementation in this repository.
python3 - "${MAPPINGS[@]}" <<'PY'
from pathlib import Path
import re
import sys

mapped = {entry.split('|', 1)[0] for entry in sys.argv[1:]}
external = {
    'contracts/interfaces/IStETH.sol:IStETH',
    'contracts/interfaces/IVRFCoordinator.sol:IVRFCoordinator',
}
declared = set()
for path in Path('contracts/interfaces').glob('*.sol'):
    source = re.sub(r'/\*.*?\*/|//[^\n]*', '', path.read_text(), flags=re.S)
    declared.update(f'{path}:{name}' for name in re.findall(r'\binterface\s+(\w+)', source))
missing = declared - mapped - external
stale = mapped | external
stale -= declared
if missing or stale:
    print(f'Interface map drift: unmapped={sorted(missing)}, stale={sorted(stale)}', file=sys.stderr)
    sys.exit(1)
PY

# Extract "<selector>\t<signature>" rows from `forge inspect ... methods` output.
get_methods() {
  local target="$1"
  if [[ -n "${CHECK_ARTIFACTS:-}" ]]; then
    python3 - "$CHECK_ARTIFACTS" "$target" <<'PY'
import json, pathlib, sys
source, name = sys.argv[2].split(':')
artifact = json.loads((pathlib.Path(sys.argv[1]) / pathlib.Path(source).name / (name + '.json')).read_text())
for signature, selector in sorted(artifact['methodIdentifiers'].items()):
    print(selector + '\t' + signature)
PY
    return
  fi
  forge inspect "$target" methods --skip test 2>/dev/null \
    | awk -F'|' '/^\|/ && $2 ~ /\(/ {
        gsub(/^[ \t]+|[ \t]+$/, "", $2);
        gsub(/^[ \t]+|[ \t]+$/, "", $3);
        if ($3 ~ /^[0-9a-fA-F]{8}$/) print $3 "\t" $2;
      }'
}

missing_total=0
warn_total=0

printf "Interface coverage check\n"
printf "========================\n\n"

for mapping in "${MAPPINGS[@]}"; do
  iface="${mapping%|*}"
  impl="${mapping#*|}"
  iface_name="${iface#*:}"
  impl_name=""

  iface_methods=$(get_methods "$iface")
  impl_methods=""
  IFS='+' read -ra impl_targets <<< "$impl"
  for target in "${impl_targets[@]}"; do
    methods=$(get_methods "$target")
    if [[ -z "$methods" ]]; then
      printf "%bFAIL%b no methods extracted from implementation %s\n" "$RED" "$NC" "$target"
      exit 1
    fi
    impl_methods+="$methods"$'\n'
    [[ -z "$impl_name" ]] || impl_name+="+"
    impl_name+="${target#*:}"
  done

  if [[ -z "$iface_methods" ]]; then
    printf "%bWARN%b %-45s no methods extracted from interface\n" "$YELLOW" "$NC" "$iface_name"
    warn_total=$((warn_total + 1))
    continue
  fi

  impl_selectors=$(printf '%s\n' "$impl_methods" | awk '{print $1}' | sort -u)
  missing=$(printf '%s\n' "$iface_methods" \
    | awk -v sels="$impl_selectors" '
        BEGIN { n = split(sels, arr, "\n"); for (i = 1; i <= n; i++) have[arr[i]] = 1 }
        { if (!have[$1]) print $0 }
      ')

  count=$(printf '%s\n' "$iface_methods" | grep -c . || true)
  if [[ -z "$missing" ]]; then
    printf "%bOK%b   %-45s -> %-25s (%d fns covered)\n" "$GREEN" "$NC" "$iface_name" "$impl_name" "$count"
    continue
  fi

  missing_count=$(printf '%s\n' "$missing" | grep -c .)
  missing_total=$((missing_total + missing_count))
  printf "%bMISS%b %-45s -> %-25s (%d missing of %d)\n" \
    "$RED" "$NC" "$iface_name" "$impl_name" "$missing_count" "$count"
  printf '%s\n' "$missing" | awk -F'\t' 'NF>1 { printf "       %s  %s\n", $1, $2 }'
done

echo
if [[ $missing_total -eq 0 && $warn_total -eq 0 ]]; then
  printf "%bPASS%b all interface functions have matching implementations\n" "$GREEN" "$NC"
  exit 0
fi

if [[ $missing_total -gt 0 ]]; then
  printf "%bFAIL%b %d declared function(s) lack implementations\n" "$RED" "$NC" "$missing_total"
fi
if [[ $warn_total -gt 0 ]]; then
  printf "%bWARN%b %d interface(s) could not be inspected\n" "$YELLOW" "$NC" "$warn_total"
fi

# An unused declaration can still be used by an external integration. Its absence
# is an interface mismatch even if this repository contains no matching call site.
exit 1
