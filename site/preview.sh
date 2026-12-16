#!/bin/sh
# Build the whole site locally from the local checkouts and serve it.
#
#   site/preview.sh
#
# Expects the layout described in site/README.md: ./ocaml (branch notes/trunk),
# ./ocaml-5.5 and ./ocaml-5.6 (worktrees of it on branches notes/5.5 and
# notes/5.6), and
# ../ocaml-gc-docs-5.5 and ../ocaml-gc-docs-5.6 (worktrees of this repository
# on branches release-5.5 and release-5.6). Links point at
# tmcgilchrist/ocaml, so they work only for commits pushed there.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
out=$root/build/site
rm -rf "$out"
"$root/site/build-edition.sh" trunk trunk/ tmcgilchrist/ocaml "$root" "$root/ocaml" "$out"
"$root/site/build-edition.sh" 5.6 5.6/ tmcgilchrist/ocaml "$root/../ocaml-gc-docs-5.6" "$root/ocaml-5.6" "$out"
"$root/site/build-edition.sh" 5.5 5.5/ tmcgilchrist/ocaml "$root/../ocaml-gc-docs-5.5" "$root/ocaml-5.5" "$out"
"$root/site/assemble.sh" "$out"
echo "Serving $out at http://localhost:8000/ (Ctrl-C to stop)"
exec python3 -m http.server --directory "$out" 8000
