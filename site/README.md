# Publishing the book

The book is published on GitHub Pages as one site with one edition per
OCaml version, side by side:

| Edition | Book text (this repo) | Notes (OCaml fork) | Site path |
|---|---|---|---|
| OCaml 5.5 (default) | branch `release-5.5` | `tmcgilchrist/ocaml` branch `notes/5.5` (upstream `5.5` plus the Notes) | `/5.5/` |
| OCaml 5.6 (pre-release) | branch `release-5.6` | `tmcgilchrist/ocaml` branch `notes/5.6` (upstream `5.6` plus the Notes) | `/5.6/` |
| OCaml trunk | branch `master` | `tmcgilchrist/ocaml` branch `notes/trunk` (upstream `trunk` plus the Notes) | `/trunk/` |

`editions.json` is the list the workflow builds and the switcher reads.
The site root redirects to the edition marked `default`.

## Branch naming

`tmcgilchrist/ocaml` is also used for ordinary compiler work, so
everything this project puts there lives under `notes/`, and nothing
else in the fork is touched:

- **`notes/<upstream-branch>`** is upstream's `<upstream-branch>` plus the
  Notes commit and the stale-comment fixes, always rebased so that it
  applies cleanly on top: `notes/trunk`, `notes/5.5`, `notes/5.6`. A
  new edition for upstream `5.7` gets `notes/5.7`.
- **`notes/archive/<upstream-branch>/<YYYYMMDD>-<sha>`** (tags) keep each
  commit a `notes/*` branch used to point at, so that source links in
  older builds keep working after a rebase.

The fork's `trunk`, `5.5`, `5.6` and other branches stay plain mirrors of
upstream (or are yours for compiler work); no workflow or script here
writes to them.

## How it fits together

- **Links point at the fork.** Each edition is built against the HEAD of its
  Notes branch, and every source link goes to
  `https://github.com/tmcgilchrist/ocaml/blob/<that commit>/...`
  (`make html REPO=tmcgilchrist/ocaml`). The commit must be pushed before the
  links work.
- **Tooling comes from `master`.** `build-edition.sh` copies the Makefile,
  `book.toml`, `tools/` and `site/` from the checkout it lives in and only
  `doc/` from the edition's branch. A release branch therefore differs from
  `master` only in `doc/`, and fixes to the tooling reach every edition.
- **The beta note** at the top of every page links to this repository's
  issues and to the page's source on GitHub. The links come from mdbook's
  GitHub and edit buttons (`git-repository-url` and `edit-url-template`
  in `book.toml`); `build-edition.sh` points the edit link at the
  edition's branch (`docs_ref`), so edits land on `release-5.5`,
  `release-5.6` or `master` as appropriate.
- **The switcher** (`version-switcher.js`, loaded through `book.toml`) finds
  the site root from mdbook's `path_to_root`, reads `versions.json`, adds a
  selector to the menu bar, and opens the same page in the other edition
  (or that edition's front page, if the page does not exist there). It also
  shows a PDF link when the edition has one, and the `banner` text from
  `editions.json` on non-default editions. In a local `make html` there is
  no `versions.json`, so it does nothing.

## Workflows

- `.github/workflows/pages.yml` builds every edition (`make check`, HTML,
  PDF) and deploys them together. It runs on pushes to `master` and
  `release-*`, after a successful rebase run, and by hand. A failing
  `make check` in any edition stops the deploy, so the live site is never
  replaced by one with broken links.
- `.github/workflows/rebase-notes.yml` runs weekly: it rebases
  the fork's `notes/trunk` onto upstream `trunk`, runs `make check`, tags the commit it
  replaces (`notes/archive/trunk/YYYYMMDD-<sha>`) so that links in earlier builds keep
  working, and force-pushes `notes/trunk` (and only that). If the rebase or the check fails, it opens an
  issue instead. It needs a secret `NOTES_PUSH_TOKEN`: a fine-grained token
  with *Contents: read and write* on `tmcgilchrist/ocaml`.

## One-time setup

1. Push the Notes branches to the fork:
   `git -C ocaml push git@github.com:tmcgilchrist/ocaml.git notes/trunk notes/5.5 notes/5.6`
   (new branches: no force needed, and the fork's `trunk`, `5.5` and `5.6`
   are left alone).
2. Push this repository to GitHub with its `master`, `release-5.5` and
   `release-5.6` branches.
3. In the repository settings, under *Pages*, set the source to
   *GitHub Actions*.
4. Add the `NOTES_PUSH_TOKEN` secret (only needed for the rebase workflow).
5. Run *Publish site* from the Actions tab, or push to `master`.

## Routine maintenance

- **Trunk:** automatic. When the rebase workflow opens an issue, rebase
  `notes/trunk` by hand, fix the Notes or the book until `make check` passes,
  and push.
- **A point release (5.5.3):** rebase the fork's `notes/5.5` onto upstream `5.5`, check
  the book against it (`make check OCAML=ocaml-5.5` with `doc/` from
  `release-5.5`), push both.
- **The pre-release (5.6):** while upstream `5.6` moves towards 5.6.0,
  rebase the fork's `notes/5.6` onto it from time to time and re-check
  `release-5.6`, as for a point release.
- **When 5.6.0 is released:** in `editions.json`, make 5.6 the default,
  drop its banner and "(pre-release)", and retire 5.5 (or keep it as an
  older edition). For the next pre-release (5.7), create the fork's `notes/5.7`
  from upstream `5.7` by backporting the trunk Notes, and `release-5.7`
  from `master` with `doc/` edited for it.

## Previewing locally

`site/preview.sh` builds every edition from the local checkouts (`./ocaml`,
`./ocaml-5.5`, `./ocaml-5.6` and the `release-5.5` and `release-5.6`
worktrees in `../ocaml-gc-docs-5.5` and `../ocaml-gc-docs-5.6`) into
`build/site` and serves it at <http://localhost:8000/>. Source links in the
preview point at the fork, so they 404 until the branches are pushed.
