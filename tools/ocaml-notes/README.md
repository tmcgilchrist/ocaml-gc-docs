# ocaml-notes

GHC-style source Notes for the OCaml tree, and link checking for documents
that refer to the source. A port of GHC's `linters/lint-notes`, with
additions for this repository's book.

## Conventions

A Note is **defined** by a comment whose first token is `Note [Title]` and
whose next line has a rule of tildes starting in the same column (GHC's
convention):

```c
/* Note [Promotion protocol]
   ~~~~~~~~~~~~~~~~~~~~~~~~~
   ...
*/
```

The form already used in `runtime/memory.c` is also a definition: the
first token of a comment line is `Note [Title]` immediately followed by a
colon (`/* Note [MM]: Enforcing the memory model.`).

Every other occurrence of `Note [Title]` is a **reference**. A reference
may be split over two lines; leading comment markers (`*`, `(*`, `//`,
`#`, `--`) on the continuation line are ignored and whitespace is
normalised, so

```c
/* ... see Note [Promotion
   protocol] in minor_gc.c. */
```

refers to `Note [Promotion protocol]`. In Markdown files, text inside code
spans and fenced code blocks is ignored.

## Modes

```
ocaml-notes [--root DIR] [--path P]... MODE

  dump | defs | refs     list definitions and references
  unreferenced           definitions nothing refers to
  broken-refs            references to undefined Notes
  broken-refs-suggest    ... with the closest definition (edit distance)
  duplicates             titles defined more than once
  check                  fail on duplicates, or on broken references not in
                         --expected FILE (--accept rewrites FILE)
  tags                   etags file of definitions (--tags FILE)
  doc-check  --doc DIR   check a Markdown document's links into the source
  doc-render --doc DIR --out DIR [--commit SHA] [--url-base URL]
                         write the document with links resolved
```

`--root` is a git checkout. Files are taken from `git ls-files` and read
from the working tree, so uncommitted Notes are seen. `--with-doc` also
counts the references made by the `--doc` document, which matters for
`unreferenced`.

Output lines follow GHC's format, so existing scripts and editor
integrations that parse `lint-notes` output work unchanged:

```
def    runtime/memory.c:44:3:     Note [MM]
ref    runtime/weak.c:230:9:     Note [MM]
```

The `check` baseline omits line numbers, as GHC's `check.sh` does, so it
does not change when code moves.

## Links in documents

`doc-check` and `doc-render` understand these link targets:

| Target | Resolves to |
|---|---|
| `src:PATH` | a file or directory |
| `src:PATH#text=STRING` | the first line of PATH containing STRING |
| `src:PATH#L123` | a fixed line (discouraged: it drifts) |
| `sym:NAME` | the definition of a C or OCaml identifier in runtime/, stdlib/, otherlibs/ or asmcomp/ |
| `sym:PATH:NAME` | the definition of NAME in PATH |
| `note:TITLE` | the definition of Note [TITLE] |

Bare `Note [Title]` text in a document is linked to the Note's definition,
and is an error if the Note does not exist. `{{commit}}`,
`{{commit-short}}`, `{{commit-date}}`, `{{commit-url}}` and
`{{ocaml-version}}` are substituted, and `{{notes-index}}` expands to a
table of every Note.

Symbol lookup is heuristic. It scores the lines where NAME occurs as a whole
word: `#define`, function definitions (a `{` before any `;` after the
parameter list), `struct`/`enum`/`typedef` definitions, global variable
definitions, `DOMAIN_STATE` entries, enum constants and struct fields, and
`let`/`type`/`external`/`val` in OCaml. A `.c` or `.h` file wins ties.
When it picks the wrong definition, qualify the link with a path.

## Validation against GHC

Run on a GHC checkout, `ocaml-notes broken-refs` reports the same broken
references as GHC's `lint-notes` (`testsuite/tests/linters/notes.stdout`).
The only differences come from files that GHC's driver excludes and from one
malformed definition. `ocaml-notes duplicates` also finds about thirty
Note titles that GHC defines more than once.

## Building and testing

```
dune build
dune test       # cram tests in test/notes.t
```

The tool depends only on the OCaml standard library and `unix`.
