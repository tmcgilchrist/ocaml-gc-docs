# Preface

This is a companion to the source code of the OCaml 5 runtime's memory
manager. It covers the garbage collector, the allocator, and the parts of
the runtime that the collector depends on: domains, stop-the-world
synchronisation, the write barrier, fibers, ephemerons, finalisers and
compaction. It is written for compiler and runtime developers who want to
change this code, or to understand it well enough to debug it.

The documentation works at two levels:

- **Notes** are long comments in the source, each with a title such as
  Note [Write barrier]. A Note sits at the code it explains and records an
  invariant: what must hold, why it holds, and what breaks if it does not.
  Other code refers to a Note by its title ("See Note [Write barrier] in
  memory.c"). A Note can be read in isolation, at the point where it
  matters.
- **A design document**, this book, gives the overview that no single Note
  can. It defines the vocabulary, shows how the pieces fit together, and
  explains how the design arrived at its current form. It refers to the
  Notes for details instead of repeating them.

The starting point for OCaml is the ICFP 2020 paper [*Retrofitting
Parallelism onto OCaml*](https://doi.org/10.1145/3408995) (Sivaramakrishnan et al.). It describes the
multicore collector and two alternative designs for its minor collector,
of which only one was merged. The code has changed a good deal since the
paper was written. The pacing model, the phase structure, compaction, the
heap layout, the ephemeron algorithm, lazy values and the handling of
fibers have all been redesigned or rewritten.
[Chapter 13](13-paper.md) lists each difference. Throughout the book,
"the paper" means this one.

## Version

This edition describes OCaml {{ocaml-version}} at commit
[`{{commit-short}}`]({{commit-url}}) ({{commit-date}}). Every link into
the source points at that commit, so line numbers in the links are exact
for that version. Links are written symbolically (by file, identifier or
Note title) and resolved when the book is built. When the code moves, a
rebuild against a newer commit updates every link. When something the book
refers to disappears, the build fails. Both are how the book stays
current; see [Keeping the document alive](#keeping-the-document-alive).

## How to read this book

[Chapter 1](01-overview.md) is a self-contained summary of the whole
system; read it first. [Chapter 2](02-values.md) covers the object
representation that the rest of the book depends on. Chapters 3 to 11
each cover one subsystem, roughly in the order in which an object meets
them. The table lists every chapter:

| Chapter | Subject |
|---|---|
| [1](01-overview.md) | Overview of the whole system: read this first |
| [2](02-values.md) | Values, blocks and headers |
| [3](03-domains.md) | Domains, interrupts, stop-the-world sections |
| [4](04-allocation.md) | Allocation and the minor heap |
| [5](05-write-barrier.md) | The write barrier and the memory model |
| [6](06-minor-gc.md) | The minor collector |
| [7](07-major-heap.md) | The major heap: pools, size classes, sweeping |
| [8](08-major-gc.md) | The major collector: colours, phases, marking, pacing |
| [9](09-weak-final-lazy.md) | Ephemerons, finalisers, lazy values, custom blocks, statmemprof |
| [10](10-fibers.md) | Fibers, stacks and continuations |
| [11](11-compaction.md) | Compaction |
| [12](12-observing.md) | Parameters, statistics, runtime events and debugging |
| [13](13-paper.md) | The paper and the implementation: what changed and when |
| [14](14-ghc.md) | A comparison with GHC's non-moving collector |

The [glossary](glossary.md) collects every term the book defines, and the
[index of Notes](notes-index.md) lists every Note in the source tree with
the chapters that cite it.

Each chapter introduces its terms before using them; a term in **bold**
is being defined. Each subsystem chapter ends with a list of the Notes
that cover its details and, where relevant, of the ways the code differs
from the paper.

Identifiers in `code font` are usually links to their definitions. The
book uses the British spelling that the runtime uses ("colour",
"finalise").

## Notes in the OCaml source

OCaml had a few Notes before this book was started, such as Note [MM] in
`runtime/memory.c`. This book adds about thirty more to the runtime, on a
branch of the compiler. The conventions are:

```c
/* Note [Title of the note]
   ~~~~~~~~~~~~~~~~~~~~~~~~
   Explanation: the invariant, why it holds, what breaks without it.

   (W1) Wrinkles, numbered, for corner cases.

   See also Note [Another note] in shared_heap.c.
*/
```

The definition is a comment whose first token is `Note [Title]`, followed
on the next line by a rule of tildes starting in the same column. OCaml's
older form, `Note [Title]:` followed by text on the same line, is also
accepted. Every other occurrence of `Note [Title]` is a reference. A
reference may break across lines inside a comment. In OCaml source the same
form is written in `(* ... *)`.

The tool `ocaml-notes` in `tools/ocaml-notes` of this repository checks
these conventions. Its modes are:

| Mode | Purpose |
|---|---|
| `defs`, `refs`, `dump` | list Note definitions and references |
| `broken-refs`, `broken-refs-suggest` | references to Notes that do not exist, with the closest existing title |
| `unreferenced` | Notes that nothing refers to |
| `duplicates` | titles defined more than once |
| `check` | fail on duplicates or on broken references not listed in a baseline file |
| `tags` | an Emacs `TAGS` file, so `M-.` on a Note title jumps to its definition |
| `doc-check`, `doc-render` | check and render this book's links into the source |

An Emacs package in `tools/emacs/ocaml-notes.el` provides
`ocaml-notes-goto` and `ocaml-notes-references` for the Note at point.

## Keeping the document alive

Three kinds of drift can make the book wrong:

1. **Links.** The book never contains a line number. It names a file
   (`src:runtime/major_gc.c`), an identifier (`sym:caml_modify`) or a
   Note, and `ocaml-notes doc-render` finds the definition at build time.
   `doc-check` fails if a file, identifier or Note no longer exists. A
   renamed function is caught the first time the book is rebuilt.
2. **Notes.** `ocaml-notes check` in the compiler tree fails on new
   broken references. A Note that is renamed or deleted while code still
   refers to it is therefore caught in the compiler's own CI.
3. **Prose.** No tool can tell that a paragraph describes behaviour that
   has since changed. The book keeps prose about details small and
   delegates them to Notes, which sit next to the code and are more likely
   to be updated by whoever changes it. Each chapter's "Changes since the
   paper" section names the pull requests it is based on. Comparing these
   with the `Changes` file is a quick way to find the chapters that a new
   release affects.

The usual update cycle is: move the compiler checkout to a new commit,
run `make check` in this repository, fix what it reports, then skim the
`Changes` entries for the runtime since the previous edition and update
the affected chapters.

## Scope

The book does not cover the compiler (except where it emits allocation,
polling or barrier code), the bytecode interpreter (except allocation),
marshalling, or platform ports. The systhreads library is covered only as
far as it interacts with domains. Statistical memory profiling and runtime
events are covered as far as the collector is concerned.

## Acknowledgements

The design described here is the work of the authors of the paper (KC
Sivaramakrishnan, Stephen Dolan, Leo White, Sadiq Jaffer, Tom Kelly, Anmol
Sahoo, Sudha Parimala, Atul Dhiman and Anil Madhavapeddy) and of the many
contributors who have maintained and reworked the runtime since it was
merged; the per-release history in [Chapter 13](13-paper.md) names them
with their changes. The outline of topics owes a debt to Nick Barnes's
[Inside OCaml](https://github.com/NickBarnes/inside-ocaml) notes.

## Licence

Copyright © 2026 Tim McGilchrist. The text of this book is licensed under
the [Creative Commons Attribution 4.0 International
licence](https://creativecommons.org/licenses/by/4.0/) (CC BY 4.0): you may
share and adapt it for any purpose, with credit. Code and comments quoted
from the OCaml sources, including the Notes, remain under the licence of
the OCaml distribution (the GNU LGPL 2.1 with the OCaml static-linking
exception). The tools that build the book are under the BSD 3-Clause
licence.
