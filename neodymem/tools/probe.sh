#!/usr/bin/env bash
# probe.sh - OCaml toplevel with a neodymem library linked the way Dune links it.
#
# usage: tools/probe.sh [LIBDIR] [ocaml args...]
#   LIBDIR defaults to lib/api; use lib/procedural, lib/store, ...
#
# Dune emits the #directory/#load directives (including the digestif backend
# and LMDB stubs), so topfind-style "unlinked Digestif" or "dllstubs mdb_drop"
# failures do not occur.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
lib="${1:-lib/api}"
shift || true
cd "$root"
init=$(mktemp)
trap 'rm -f "$init"' EXIT
opam exec --switch=default -- dune ocaml top "$lib" 2>/dev/null | grep '^#' > "$init"
# The bytecode LMDB stubs leave mdb_* undefined; resolve them against the
# system shared library the way a linked test executable would.
for so in /usr/lib/liblmdb.so /usr/lib/x86_64-linux-gnu/liblmdb.so; do
  if [ -e "$so" ]; then
    export LD_PRELOAD="${LD_PRELOAD:+$LD_PRELOAD:}$so"
    break
  fi
done
exec opam exec --switch=default -- ocaml -init "$init" "$@"
