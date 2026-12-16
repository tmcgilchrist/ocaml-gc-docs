# The OCaml 5 Garbage Collector: a companion to the source

A living design document for the OCaml 5 memory manager (the garbage
collector, the allocator, domains and stop-the-world synchronisation,
the write barrier, fibers, ephemerons, finalisers and compaction), plus
the tooling that keeps it tied to the source. It follows GHC's
practice: **Notes** in the source explain local invariants, and a
**design document** gives the overall picture and links to them.

| Path | What |
|---|---|
| `doc/` | the book (Markdown; preface, 14 chapters, glossary, Notes index, references) |
| `ocaml/` | the OCaml checkout the book describes; branch `gc-notes` carries the new Notes and stale-comment fixes as comment-only commits |
| `tools/ocaml-notes/` | Notes linter and link checker/renderer (port of GHC's `lint-notes`) |
| `tools/emacs/ocaml-notes.el` | jump to a Note's definition / list its references from Emacs |
| `tools/pandoc/links.lua` | rewrites cross-chapter links for the single-file PDF |
| `expected-broken-note-refs` | baseline for `make check-notes` (empty: no broken references) |
| `findings/` | bugs and stale comments found while writing (see `findings/README.md`) |

## Building

Requirements: OCaml ≥ 4.14 and dune (for the tool), mdbook (HTML),
pandoc and xelatex (PDF).

```sh
make check      # lint Notes in ./ocaml and every link in the book
make html       # build/html/index.html
make pdf        # build/ocaml-gc.pdf
make tags       # ./ocaml/TAGS for M-. on Note titles
make test       # ocaml-notes tests
```

Links into the source are written symbolically (`sym:caml_modify`,
`src:runtime/major_gc.c`, or just `Note [Write barrier]` in prose) and
resolved at build time to GitHub URLs pinned at `HEAD` of `./ocaml`. The
renderer warns if files in `./ocaml` have uncommitted changes, since line
numbers then come from the working tree. Until `gc-notes` is on GitHub,
build with `make html URL_BASE=https://github.com/<fork>/ocaml/blob/<sha>`.

## Keeping it current

See "Keeping the document alive" in the preface. In short: move `ocaml/`
to a new commit, run `make check`, fix what it reports, then read the
runtime entries in `Changes` since the last edition and update the
chapters they touch.
