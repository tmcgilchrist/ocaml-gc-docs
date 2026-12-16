A small source tree with both definition styles, a reference split
across a line, a broken reference, and a duplicate.

  $ git init -q tree && cd tree
  $ mkdir runtime
  $ cat > runtime/a.c <<'EOF'
  > /* Note [Colour rotation]
  >    ~~~~~~~~~~~~~~~~~~~~~~
  >    The meanings of the colours rotate at the end of each cycle. */
  > 
  > /* Note [MM]: Enforcing the memory model.
  >    See Note [Colour
  >    rotation] above. */
  > int f(void) { return 0; /* See Note [No such note] */ }
  > EOF
  $ cat > runtime/b.ml <<'EOF'
  > (* Note [Colour rotation]
  >    ~~~~~~~~~~~~~~~~~~~~~~
  >    A duplicate. See Note [MM] in a.c. *)
  > let g x = x
  > EOF
  $ git add . && git -c user.name=t -c user.email=t@example.com commit -qm init

  $ ocaml-notes dump
  ref    runtime/a.c:6:7:     Note [Colour rotation]
  ref    runtime/a.c:8:31:     Note [No such note]
  ref    runtime/b.ml:3:20:     Note [MM]
  def    runtime/a.c:1:3:     Note [Colour rotation]
  def    runtime/a.c:5:3:     Note [MM]
  def    runtime/b.ml:1:3:     Note [Colour rotation]

  $ ocaml-notes broken-refs-suggest
  ref    runtime/a.c:8:31:     Note [No such note]
    >def    runtime/a.c:1:3:     Note [Colour rotation]

  $ ocaml-notes unreferenced

  $ ocaml-notes check
  duplicate definition:
    def    runtime/a.c:1:3:     Note [Colour rotation]
    def    runtime/b.ml:1:3:     Note [Colour rotation]
  + ref    runtime/a.c:     Note [No such note]
  3 Note definitions, 3 references, 1 broken (1 new), 1 duplicated
  [1]

Accepting the current state records the broken reference in a baseline
(without line numbers, so it does not churn); duplicates still fail.

  $ ocaml-notes check --expected ../expected --accept
  duplicate definition:
    def    runtime/a.c:1:3:     Note [Colour rotation]
    def    runtime/b.ml:1:3:     Note [Colour rotation]
  Accepted 1 broken note reference(s) into ../expected
  [1]

A document that links into the tree.

  $ mkdir ../doc
  $ cat > ../doc/ch.md <<'EOF'
  > # Chapter
  > 
  > The colours rotate (Note [Colour rotation]); see [`f`](sym:f) in
  > [a.c](src:runtime/a.c#text=memory model), and [here](note:MM).
  > `Note [Not checked inside code]` and [bad](sym:nonexistent).
  > Pinned at {{commit-short}}.
  > EOF
  $ ocaml-notes doc-check --doc ../doc --commit 0123456789abcdef 2>&1
  doc/ch.md:5: no definition of nonexistent found
  doc-check: 1 file(s), 3 Note(s) in source, links pinned at 0123456789, 1 error(s)
  [1]
  $ ocaml-notes doc-render --doc ../doc --out ../out --commit 0123456789abcdef 2>/dev/null
  doc-render: 1 file(s), 3 Note(s) in source, links pinned at 0123456789, 1 error(s)
  [1]
  $ cat ../out/ch.md
  # Chapter
  
  The colours rotate ([Note [Colour rotation]](https://github.com/ocaml/ocaml/blob/0123456789abcdef/runtime/a.c#L1)); see [`f`](https://github.com/ocaml/ocaml/blob/0123456789abcdef/runtime/a.c#L8) in
  [a.c](https://github.com/ocaml/ocaml/blob/0123456789abcdef/runtime/a.c#L5), and [here](https://github.com/ocaml/ocaml/blob/0123456789abcdef/runtime/a.c#L5).
  `Note [Not checked inside code]` and [bad](sym:nonexistent).
  Pinned at 0123456789.
