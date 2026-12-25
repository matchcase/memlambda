#!/usr/bin/env bash
# §17.5 release-link CI gate.
#
# Enforces the §17.5 segregation discipline: production targets MUST
# NOT depend on any [neodymem.X_testing] library.  Such libraries hold
# adversarial constructors (Time_testing.mint, Defaults_testing.force_fire,
# etc.) that bypass invariants the production substrate relies on.
#
# Production targets = every dune file EXCEPT:
#   - test/**/dune                       (tests are allowed to link _testing)
#   - lib/*_testing/dune                 (testing libs themselves)
#   - bench/**/dune                      (benchmarks reuse adversarial setup)
#
# Failure mode: a release-build cmxa that links a _testing library
# carries debug-only constructors into the production binary, violating
# §17.5.  The gate catches this at CI time before the diff lands.
#
# Exits 0 on clean, 1 on any cross-link.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Scope find to known source dirs so we work both in-tree and inside
# the dune sandbox (where the project root lives under _build/default).
search_roots=()
for d in lib bin test tool bench; do
  [[ -d "$ROOT/$d" ]] && search_roots+=("$ROOT/$d")
done

# Portable array fill: [mapfile] is bash-4-only (macOS ships bash 3.2),
# so read the [find] output line-by-line instead.
all_dunes=()
while IFS= read -r _dune; do
  [[ -z "$_dune" ]] && continue
  all_dunes+=("$_dune")
done < <(find "${search_roots[@]}" -type f -name dune | sort -u)

violations=()

for f in "${all_dunes[@]}"; do
  # Skip allowed paths.
  case "$f" in
    "$ROOT"/test/*/dune)         continue ;;
    "$ROOT"/test/dune)           continue ;;
    "$ROOT"/lib/*_testing/dune)  continue ;;
    "$ROOT"/bench/*/dune)        continue ;;
    "$ROOT"/bench/dune)          continue ;;
  esac

  # Extract any neodymem.<x>_testing references in this dune file.
  hits=$(grep -oE 'neodymem\.[a-z_]+_testing' "$f" 2>/dev/null | sort -u || true)

  if [[ -n "$hits" ]]; then
    violations+=("$f")
    # [realpath --relative-to] is GNU-only; strip the [$ROOT/] prefix
    # by hand so the diagnostic stays portable on BSD/macOS.
    rel="${f#"$ROOT"/}"
    echo "check_release_link: FAIL: $rel links _testing library:" >&2
    while IFS= read -r h; do
      [[ -z "$h" ]] && continue
      echo "  - $h" >&2
    done <<< "$hits"
  fi
done

if [[ ${#violations[@]} -gt 0 ]]; then
  echo "" >&2
  echo "  §17.5 forbids release-build targets from linking neodymem.X_testing." >&2
  echo "  Move the offending consumer under test/ or bench/, or refactor the" >&2
  echo "  shared logic into a non-_testing library." >&2
  exit 1
fi

count=$(grep -hcE 'neodymem\.[a-z_]+_testing' "$ROOT"/lib/*_testing/dune 2>/dev/null | head -1 || echo 0)
total=${#all_dunes[@]}
echo "check_release_link: OK ($total dune files scanned, no production target links any _testing library)."
