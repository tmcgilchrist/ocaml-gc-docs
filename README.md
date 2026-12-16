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
| `ocaml/` | the OCaml checkout the book describes; branch `notes/trunk` carries the Notes and stale-comment fixes as comment-only commits on top of upstream `trunk` (the worktrees `ocaml-5.5/` and `ocaml-5.6/`, branches `notes/5.5` and `notes/5.6`, do the same on top of upstream `5.5` and `5.6`); see the branch naming in [site/README.md](site/README.md) |
| `tools/ocaml-notes/` | Notes linter and link checker/renderer (port of GHC's `lint-notes`) |
| `tools/emacs/ocaml-notes.el` | jump to a Note's definition / list its references from Emacs |
| `site/`, `.github/workflows/` | publishing: one site with a 5.5 and a trunk edition and a switcher between them (see `site/README.md`) |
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
numbers then come from the working tree. The Notes are on a fork, so build
with `make html REPO=tmcgilchrist/ocaml`; links work once the commit is
pushed there.

## Publishing

The published site has three editions, OCaml 5.5 (branch `release-5.5`,
the default), the OCaml 5.6 pre-release (`release-5.6`) and trunk
(`master`), with a switcher between them. See
`site/README.md` for the setup, the workflows and `site/preview.sh`.

## Licence

The book (`doc/`, `findings/README.md`) is © 2026 Tim McGilchrist under
CC BY 4.0; the code is under the BSD 3-Clause licence; quoted OCaml
sources keep OCaml's licence. See [`LICENSE.md`](LICENSE.md).

## Keeping it current

See "Keeping the document alive" in the preface. In short: move `ocaml/`
to a new commit, run `make check`, fix what it reports, then read the
runtime entries in `Changes` since the last edition and update the
chapters they touch.
