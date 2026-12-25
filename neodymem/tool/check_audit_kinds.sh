#!/usr/bin/env bash
# §21.6 audit-kind CI gate.
#
# Extracts the closed v1_kinds registry from lib/core/audit.ml and
# checks that every audit kind emitted under lib/ is in the registry.
#
# Emission patterns recognized:
#   ~kind:"<id>"                      (Api.emit_audit ~kind:"...")
#   Atms.emit_audit <h> "<id>"        (Atms.emit_audit on atms.ml hook)
#   emit_audit t "<id>"               (intra-Atms call)
#
# Exits 0 on clean, 1 on any unregistered kind.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
AUDIT_ML="$ROOT/lib/core/audit.ml"
LIB_DIR="$ROOT/lib"

if [[ ! -f "$AUDIT_ML" ]]; then
  echo "check_audit_kinds: cannot find $AUDIT_ML" >&2
  exit 2
fi

# Parse v1_kinds list: every quoted string between `let v1_kinds = [`
# and the closing `]`.  awk extracts the block, then grep -oE pulls
# the bare identifiers.
registry=$(awk '
  /let v1_kinds = \[/ { inside=1; next }
  inside && /^\]/      { inside=0 }
  inside { print }
' "$AUDIT_ML" | grep -oE '"[a-z][a-z0-9_]*"' | tr -d '"' | sort -u)

if [[ -z "$registry" ]]; then
  echo "check_audit_kinds: failed to extract v1_kinds from $AUDIT_ML" >&2
  exit 2
fi

# Collect emitted kinds across all three patterns.
emitted=$(
  {
    grep -hrEo '~kind:"[a-z][a-z0-9_]*"'              "$LIB_DIR" 2>/dev/null | sed -E 's/^~kind:"//; s/"$//'
    grep -hrEo 'Atms\.emit_audit[^"]*"[a-z][a-z0-9_]*"' "$LIB_DIR" 2>/dev/null | grep -oE '"[a-z][a-z0-9_]*"$' | tr -d '"'
    grep -hrEo 'emit_audit[[:space:]]+t[[:space:]]+"[a-z][a-z0-9_]*"' "$LIB_DIR" 2>/dev/null | grep -oE '"[a-z][a-z0-9_]*"$' | tr -d '"'
  } | sort -u
)

# kinds emitted but not registered
unregistered=$(comm -23 <(echo "$emitted") <(echo "$registry") || true)

if [[ -n "$unregistered" ]]; then
  echo "check_audit_kinds: FAIL: emitted kinds not in §21.6 registry:" >&2
  while IFS= read -r k; do
    [[ -z "$k" ]] && continue
    echo "  - $k" >&2
    grep -rEn "(\"$k\"|~kind:\"$k\")" "$LIB_DIR" 2>/dev/null \
      | grep -E "(emit_audit|~kind:)" | head -3 | sed 's/^/      /' >&2
  done <<< "$unregistered"
  echo "" >&2
  echo "  Add the kind to lib/core/audit.ml v1_kinds, or rename the emission." >&2
  exit 1
fi

count_reg=$(echo "$registry"  | grep -c . || true)
count_emit=$(echo "$emitted" | grep -c . || true)
echo "check_audit_kinds: OK ($count_emit emitted kinds all in registry of $count_reg)."
