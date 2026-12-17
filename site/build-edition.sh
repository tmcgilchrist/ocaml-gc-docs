#!/bin/sh
# Build one edition of the book into OUT_ROOT/PATH.
#
#   site/build-edition.sh NAME PATH REPO BOOK_DIR OCAML_DIR OUT_ROOT [pdf]
#
# NAME      edition name from site/editions.json (picks the branch that
#           edit links point to)
# PATH      its subdirectory on the site, e.g. 5.5/
# REPO      GitHub OWNER/NAME holding HEAD of OCAML_DIR (where links point)
# BOOK_DIR  a checkout of this repository at the edition's branch; only its
#           doc/ directory is used
# OCAML_DIR the OCaml checkout with the edition's Notes, at the commit to pin
# OUT_ROOT  the site being assembled
# pdf       also build the PDF (needs pandoc and xelatex)
#
# The tooling (Makefile, book.toml, tools/, site/) always comes from the
# checkout this script lives in, so edition branches only need to differ in
# doc/. The build happens in a temporary copy; BOOK_DIR is not modified.
# SITE_BASE (default /) is the path the whole site is served under.
set -eu

[ $# -ge 6 ] || { sed -n '2,18p' "$0"; exit 2; }
name=$1 path=$2 repo=$3 book=$4 ocaml=$5 out=$6 pdf=${7:-}
here=$(cd "$(dirname "$0")/.." && pwd)
ocaml=$(cd "$ocaml" && pwd)
book=$(cd "$book" && pwd)
mkdir -p "$out"; out=$(cd "$out" && pwd)

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -R "$here/Makefile" "$here/book.toml" "$here/expected-broken-note-refs" \
      "$here/site" "$work/"
mkdir -p "$work/tools"
for t in "$here"/tools/*; do
  case $t in */ocaml-notes) ;; *) cp -R "$t" "$work/tools/" ;; esac
done
# Copy the tool's sources but not its _build directory.
mkdir -p "$work/tools/ocaml-notes"
(cd "$here/tools/ocaml-notes" && \
  find . -path ./_build -prune -o -type f -print | \
  while read -r f; do mkdir -p "$work/tools/ocaml-notes/$(dirname "$f")"; \
    cp "$f" "$work/tools/ocaml-notes/$f"; done)
cp -R "$book/doc" "$work/doc"

# Edit links go to the edition's branch of this repository (docs_ref).
docs_ref=$(python3 -c 'import json,sys
for e in json.load(open(sys.argv[1]))["editions"]:
    if e["name"] == sys.argv[2]: print(e["docs_ref"])' "$here/site/editions.json" "$name")
if [ -n "$docs_ref" ]; then
  MDBOOK_OUTPUT__HTML__EDIT_URL_TEMPLATE="https://github.com/tmcgilchrist/ocaml-gc-docs/edit/$docs_ref/{path}"
  export MDBOOK_OUTPUT__HTML__EDIT_URL_TEMPLATE
fi

echo "== edition $name: $(git -C "$ocaml" rev-parse --short HEAD) of $repo"
make -C "$work" check OCAML="$ocaml"
make -C "$work" html OCAML="$ocaml" REPO="$repo" \
  SITE_URL="${SITE_BASE:-/}$path"
if [ "$pdf" = pdf ]; then
  if make -C "$work" pdf OCAML="$ocaml" REPO="$repo" \
       ${MAINFONT:+MAINFONT="$MAINFONT"} ${MONOFONT:+MONOFONT="$MONOFONT"}; then
    cp "$work/build/ocaml-gc.pdf" "$work/build/html/ocaml-gc.pdf"
  else
    echo "warning: PDF build failed for edition $name; publishing HTML only" >&2
  fi
fi
rm -rf "${out:?}/$path"
mkdir -p "$out/$path"
cp -R "$work/build/html/." "$out/$path"
