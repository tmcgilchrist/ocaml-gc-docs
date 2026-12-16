# 10. Fibers, stacks and the GC

Effect handlers run computations on **fibers**: stacks that the runtime
allocates and frees itself, outside the OCaml heap. To the collector a
fiber stack is a large, mutable root set that the mutator writes with no
write barrier at all. Two ideas make this work. First, a suspended
stack is reachable only through a small heap object, the continuation,
so the collector can find stacks by tracing. Second, under
snapshot-at-the-beginning, a suspended stack must be scanned before it
runs again during marking; the continuation's header colour serves as
the lock that lets the resuming mutator and marking domains agree on who
scans it.

**Source files:** [`runtime/fiber.c`](src:runtime/fiber.c),
[`runtime/caml/fiber.h`](src:runtime/caml/fiber.h),
[`runtime/caml/stack.h`](src:runtime/caml/stack.h),
[`runtime/roots.c`](src:runtime/roots.c),
[`runtime/frame_descriptors.c`](src:runtime/frame_descriptors.c),
[`runtime/major_gc.c`](src:runtime/major_gc.c) (`caml_darken_cont`),
[`runtime/minor_gc.c`](src:runtime/minor_gc.c),
[`runtime/amd64.S`](src:runtime/amd64.S) (and the other architectures),
[`runtime/interp.c`](src:runtime/interp.c) (bytecode),
[`stdlib/effect.ml`](src:stdlib/effect.ml).

## 10.1 Effect handlers in one paragraph

`Effect.Deep.match_with f x h` allocates a new fiber and runs `f x` on
it, with the handler `h` installed at the fiber's base. `perform e`
suspends the current fiber (and any fibers between it and the handler)
and runs the handler's effect case on the parent fiber, passing it a
**continuation** `k` that captures the suspended fibers. `continue k v`
resumes them where `perform` left off, with the handler's fiber as their
parent again; `discontinue k exn` resumes them by raising `exn` at the
`perform`. A continuation can be resumed at most once: the second attempt
raises `Effect.Continuation_already_resumed`. When the computation on a
fiber returns or raises, the fiber is freed and the handler's value or
exception case runs on the parent. With `Effect.Shallow`, a handler
handles only the first effect, and each resumption
(`continue_with k v h`) supplies the handler for the rest of the
computation.
See the PLDI 2021 paper [*Retrofitting Effect Handlers onto OCaml*](https://doi.org/10.1145/3453483.3454039) and the
summary at the top of [`fiber.h`](src:runtime/caml/fiber.h#text=Overview of the stack switching primitives).

## 10.2 Fiber stacks live outside the heap

A fiber's stack is allocated with `caml_stat_alloc`, or with `mmap`
when the runtime is built with `USE_MMAP_MAP_STACK`
([#10875](https://github.com/ocaml/ocaml/pull/10875)), by
[`alloc_for_stack`](sym:alloc_for_stack). It is not a block: it has no
header, the marker cannot mark it, and the sweeper never sees it. Each
allocation holds a [`struct stack_info`](sym:runtime/caml/fiber.h:stack_info)
at the low end, the OCaml stack, and a
[`struct stack_handler`](sym:runtime/caml/fiber.h:stack_handler) at the
high end, rounded so that the stack pointer is 16-byte aligned:

```text
 high addresses
+------------------------------+
| struct stack_handler         |  handle_value, handle_exn, handle_effect
|                              |  (OCaml closures: GC roots), parent
+------------------------------+ <- Stack_high(stk) = stk->handler
| caml_runstack /              |
| caml_start_program frame     |
+------------------------------+
| OCaml frames                 |  grow downwards
|            ...               | <- stk->sp when suspended
+------------------------------+ <- Stack_threshold_ptr(stk)
| red zone (Stack_threshold)   |
+------------------------------+ <- Stack_base(stk)
| struct stack_info            |  sp, exception_ptr, handler,
|                              |  cache_bucket, size, id
+------------------------------+ <- stk (Caml_state->current_stack)
 low addresses
```

The handler's `parent` field links a fiber to the fiber that will
resume when it finishes, giving a chain from the current fiber down to
the domain's main stack; [`Stack_parent`](sym:Stack_parent) reads it.
The three closures in the handler are values and must be scanned with
the stack.

OCaml code refers to a fiber by the tagged pointer
[`Val_ptr(stk)`](sym:Val_ptr), which has its low bit set and so reads as
an immediate (see [Chapter 2](02-values.md)). This is how a stack is
passed between OCaml and the runtime (`caml_alloc_stack` returns one)
without the collector trying to follow it. The domain's running fiber
is `Caml_state->current_stack`.

`Caml_state->c_stack` is a list of
[`struct c_stack_link`](sym:runtime/caml/fiber.h:c_stack_link) records,
one for each switch from OCaml to C, holding the OCaml stack and the
stack pointer at which OCaml code called C. Registers live across a call
into the runtime are spilled into a `gc_regs` bucket on the C heap; the
bucket in use is `Caml_state->gc_regs`, and each OCaml-stack chunk
started by a callback saves the previous one. Both structures are
described in [`fiber.h`](src:runtime/caml/fiber.h#text=gc_regs).

## 10.3 The stack cache

New fibers start small: `caml_fiber_wsz` words, twice `Stack_threshold`
(64 words). Fibers are created and freed often, so
each domain keeps a cache of free stacks in five size classes,
`caml_fiber_wsz × 2^k` for k < 5
([`stack_cache_bucket`](sym:stack_cache_bucket)). Other sizes, such as
the main stack (4096 words by default), are not cached.
[`alloc_size_class_stack_noexc`](sym:alloc_size_class_stack_noexc)
takes a stack from the cache if it can and allocates one otherwise.
[`caml_free_stack`](sym:caml_free_stack) pushes a cachable stack onto
the *current* domain's cache, up to
[`caml_cache_stacks_per_class`](sym:caml_cache_stacks_per_class) stacks
per class (128, or 1 with `mmap` stacks), and releases it otherwise. The
cache was bounded, and is freed when the domain terminates, since
[#14940](https://github.com/ocaml/ocaml/pull/14940). While a stack sits
in the cache its `exception_ptr` field links the free list and its `id`
field counts the stacks in the bucket.

A stack is not tied to the domain that allocated it. A continuation may
be resumed on another domain, and the stack goes into the cache of the
domain on which its fiber finishes.
[`caml_live_stacks_memory`](sym:caml_live_stacks_memory) counts the
memory of all stacks, cached ones included
([#14168](https://github.com/ocaml/ocaml/pull/14168)).

## 10.4 Growing a stack

Native code checks for stack overflow in the prologue of every function
whose frame might not fit: it compares the stack pointer, minus the
frame size and a threshold, with `Caml_state->current_stack` (the
`stack_info` at the low end of the stack) and on failure calls
`caml_call_realloc_stack`. The bytecode interpreter checks before it
pushes, and native callbacks from C call
[`caml_maybe_expand_stack`](sym:caml_maybe_expand_stack) before running
OCaml code.

[`caml_try_realloc_stack`](sym:caml_try_realloc_stack) doubles the size
until the request fits, failing once `caml_max_stack_wsize` (the
`OCAMLRUNPARAM=l` limit) would be exceeded, which raises
`Stack_overflow`. It allocates a new stack with the same handlers, parent
and `id`, copies the used part, and fixes every pointer into the old
stack:

- the chain of exception-handler records, whose links are absolute
  addresses in native code
  ([`caml_rewrite_exception_stack`](sym:caml_rewrite_exception_stack));
  bytecode uses offsets and needs nothing;
- every `c_stack_link` that refers to the old stack. There may be several,
  because callbacks from C run on the current stack;
- with frame pointers, the saved frame-pointer chain
  ([`relocate_frame_pointers`](sym:relocate_frame_pointers),
  [#13635](https://github.com/ocaml/ocaml/pull/13635)).

It then frees the old stack. Only the *current* stack is ever
reallocated, and this is what keeps the fix-ups local. No heap object
refers to a running stack, because
[`caml_continuation_use`](sym:caml_continuation_use) empties the
continuation before the stack is resumed (10.5). The function is marked
`CAMLnoalloc`, so no collection can observe the intermediate state.

## 10.5 Continuations

A continuation is a block with [`Cont_tag`](sym:Cont_tag) and a single
field ([#14469](https://github.com/ocaml/ocaml/pull/14469); it had two
since [#12735](https://github.com/ocaml/ocaml/pull/12735)). The field
holds `Val_ptr(cont_tail)`, where `cont_tail` is the fiber whose handler
caught the effect, or `Val_ptr(NULL)` once the continuation has been
used. The suspended fibers form a chain through their parent links, from
`cont_head`, the fiber that performed, to `cont_tail`. Instead of storing
`cont_head` in a second field, the parent of `cont_tail` points back to
`cont_head`, closing a cycle:

```text
continuation            cont_head  --parent-->  ...  --parent-->  cont_tail
 [ Val_ptr(tail) ] ------------------------------------------------^   |
                            ^------------------parent-----------------+
```

To resume, the runtime reads `cont_head` from `Stack_parent(cont_tail)`,
sets `Stack_parent(cont_tail)` to the current fiber, and switches to
`cont_head`. A freshly allocated fiber has no parent yet and is its own
head.

**Every continuation is born young.** In native code the compiler
allocates the continuation on the minor heap as an argument of the call
to `caml_perform` (the `Pperform` case of
[`cmmgen.ml`](src:asmcomp/cmmgen.ml#text=| Pperform ->)), which
initialises its field with a plain store. That store needs the
continuation to be still young, but in 5.6 the continuation is allocated
before the effect argument is evaluated, and nothing stops that
evaluation from allocating. A minor collection there promotes the still
empty continuation, so the fiber stack that `caml_perform` then stores
into it is never scanned as a minor root
([10.6](#106-stacks-as-roots)), and memory is corrupted. This is a known
bug
([#15196](https://github.com/ocaml/ocaml/issues/15196)); the development
version after 5.6 evaluates the argument first and allocates nothing
between the continuation and the call
([#15203](https://github.com/ocaml/ocaml/pull/15203)). Bytecode allocates
it in the `PERFORM` instruction. C callbacks also allocate young continuations
([10.6](#106-stacks-as-roots)).

**Linearity.**
[`caml_continuation_use_noexc`](sym:caml_continuation_use_noexc) takes
the stack out of a continuation by replacing the field with
`Val_ptr(NULL)`, with a CAS unless the domain is alone; if another
domain got there first it returns `Val_ptr(NULL)`, and the resume
primitive or [`caml_continuation_use`](sym:caml_continuation_use) raises
`Continuation_already_resumed`. A stack therefore runs on at most one
domain at a time, and no continuation ever refers to a running stack.
[`caml_continuation_replace`](sym:caml_continuation_replace) puts a stack
back; it is used only by
[`caml_get_continuation_callstack`](sym:runtime/backtrace_nat.c:caml_get_continuation_callstack),
which reads the frames of a suspended continuation without resuming it,
inside a `CAMLnoalloc` block, so that no collection sees the empty field.
An unsafe `caml_drop_continuation` primitive was removed in
[#12994](https://github.com/ocaml/ocaml/pull/12994).

## 10.6 Stacks as roots

**Scanning a native stack.** [`caml_scan_stack`](sym:caml_scan_stack)
applies a scanning action to every live value in a chain of fibers,
starting at a given fiber and following parent links, and stopping if
the chain returns to its start (a continuation's cycle). For each fiber,
[`scan_stack_frames`](sym:scan_stack_frames) walks the frames from `sp`
upwards. The return address saved below each frame is looked up in the
**frame table**, a hash table built from the frame descriptors that the
native compiler emits for every call site
([`caml_find_frame_descr`](sym:caml_find_frame_descr)). A frame
descriptor gives the frame's size and the offsets of its live values:
an even offset is a stack slot, an odd one a register saved in the
current `gc_regs` bucket. A descriptor marked as a return to C ends a
chunk of OCaml frames: the scanner reloads `gc_regs` from the chunk
header and continues with the next chunk, up to `Stack_high`. Finally it
applies the action to the three handler closures.

The frame table is changed only inside STW sections; frametables that
are unregistered are kept in a "zombie" list until the next
registration ([`frame_descriptors.c`](src:runtime/frame_descriptors.c#text=We keep the list of frametables which need to be removed)).
A mutator that scans a continuation outside any STW section (10.8) can
therefore read the table without a lock.

**Bytecode** stacks have no frame descriptors. The bytecode
`caml_scan_stack` passes every word between `sp` and `Stack_high` to the
action, except code pointers, which it recognises by looking them up
among the registered code fragments (when the action ignores everything
outside the minor heap, it skips this test).

**Which stacks are roots.** A domain's roots include its current fiber
and, through the parent links, every fiber below it:
[`caml_do_local_roots`](sym:caml_do_local_roots) scans the C local roots
and then `caml_scan_stack(current_stack)`, using the domain's `gc_regs`.
Systhreads that are not running have their own current stack, local
roots and `gc_regs`; the systhreads library scans them through
`caml_scan_roots_hook`
([`caml_thread_scan_roots`](sym:caml_thread_scan_roots)). Every other
fiber is suspended, and is reachable only through a continuation. The
collector finds those stacks by tracing, when it reaches the
continuation.

A C callback into OCaml clears the parent link of the current fiber, so
that an effect performed in the callback does not cross into the C
code's caller, and parks the old parent chain in a fresh continuation
held as a local root
([`alloc_and_clear_stack_parent`](sym:alloc_and_clear_stack_parent) in
[`callback.c`](src:runtime/callback.c)). The parent chain stays
reachable while the callback runs, and is taken back with
`caml_continuation_use` ([#14337](https://github.com/ocaml/ocaml/pull/14337)
fixed a path that dropped it without doing so).

## 10.7 Generational stack scanning

At every minor collection, the domain's current stack must be scanned
for pointers into the minor heap. Deep recursion would make this cost
proportional to the stack depth at every minor collection. On POWER,
RISC-V and ARM64 the runtime avoids rescanning frames that cannot have
changed (Note [Generational stack scanning]). The minor collector scans
with the flag `SCANNING_ONLY_RECENT_FRAMES`: it sets a mark bit
(`CODE_POINTER_MARK_BIT`) in the saved return address of each frame it
scans, and stops at the first frame whose return address is already
marked.

A frame's slots are written only by its own function, which runs again
only after the frames above it have been popped, and reaches the GC only
through a new call that saves a new, unmarked return address. A marked
return address thus identifies a frame that has not run since an earlier
minor collection scanned it, and its young pointers were updated then.
The bit must be ignored by every other reader of return addresses. The
hardware ignores it on return on POWER, RISC-V and ARM64 Linux; on other
ARM64 systems, including macOS, the compiler masks the top byte before
every `ret`. The major collector and compaction scan with no flag and
mask the bit off. amd64 and s390x define no mark bit and always scan the
whole stack. The scheme came back from OCaml 4 in
[#13594](https://github.com/ocaml/ocaml/pull/13594).

## 10.8 Fibers at minor GC

A suspended stack is written only while it runs, so it can acquire young
pointers only while it is part of some domain's or systhread's current
fiber chain. At the next minor collection, every stack that has run since
the last one is either still part of such a chain, which is scanned as a
root, or held by the young continuation created when it stopped running
(by `perform`, or when a C callback parked it), or unreachable. So when
[`oldify_one`](sym:oldify_one) promotes a young `Cont_tag` block, it
also scans the stack chain it owns with the minor collector's scanning
action and flags. Generational stack scanning applies here too.

An *old* continuation needs no remembered-set entry for its stack. Its
stack has not run since the continuation was promoted, since running it
would have emptied the continuation. Any young pointers it had when it
was suspended were updated when the young continuation that captured it
was promoted.

## 10.9 Continuation marking

**Why a stack must be scanned before it runs.** The major collector's
deletion barrier preserves snapshot-at-the-beginning only for writes to
heap blocks (see [Chapter 5](05-write-barrier.md)). Stack slots are
written with plain stores. A running stack is therefore treated as a
root set: each domain's current fiber chain is scanned once, when
marking starts ([`caml_mark_roots_stw`](sym:caml_mark_roots_stw)), and
any value it holds afterwards is either covered by the snapshot or
allocated during marking. A stack suspended in an *old* continuation is
different: it has not been scanned in this cycle. If the mutator resumed
it unscanned, the resumed code could load a value that only the stack
referenced and store it into a block that is already MARKED. Nothing
would ever mark the value, and the sweeper would free it while it is
reachable. So, once marking has started, an old suspended stack must be
scanned before it runs again.

Marking domains find suspended stacks by tracing, at the same time as
mutators resume them; a stack must be scanned exactly once, and must not
run while a domain is scanning it. The paper (§5.4) takes a "lock on the
fiber" while scanning; a mutator that wants to switch to a locked fiber
waits, and a marker that finds one skips it. The implementation uses the
continuation's colour bits as the lock
([`caml_darken_cont`](sym:caml_darken_cont), owned by
[Chapter 8](08-major-gc.md)):

```text
             CAS by the scanning domain           release store
UNMARKED  ---------------------------->  NOT_MARKABLE  ------------>  MARKED
                                        (whole fiber chain scanned
                                         with caml_darken)
```

The domain whose CAS from UNMARKED to NOT_MARKABLE succeeds scans the
whole chain of fibers owned by the continuation, darkening every value,
and then publishes MARKED with a release store. Marking loops call
`caml_darken_cont` only for UNMARKED continuations, so a marker that finds
NOT_MARKABLE treats the block as already done and moves on.
`caml_darken_cont` itself spins until it reads MARKED with an acquire
load. Continuations are never pushed on the mark stack.

On the mutator side,
[`caml_continuation_use_noexc`](sym:caml_continuation_use_noexc) calls
`caml_darken_cont` before taking the stack, if the continuation is old
and marking has started. The resuming mutator therefore either wins the
CAS and scans the stack itself, or waits until the domain that won has
finished. Compared with the paper:

- the lock is on the continuation object, not on the stack;
- a mutator that finds the continuation unlocked does the scan itself,
  rather than waiting for a marker;
- the acquire load on MARKED orders the scanner's reads of the stack
  before anything the resumer does to it, including freeing it when the
  fiber ends ([#12969](https://github.com/ocaml/ocaml/pull/12969) fixed a
  race with `caml_free_stack`).

Two cases need no darkening. In `Phase_sweep_main`, MARKED means nothing
yet, so `caml_continuation_use_noexc` tests `caml_marking_started()`
(added with the mark delay,
[#13580](https://github.com/ocaml/ocaml/pull/13580)). And young
continuations are exempt: marking starts at the end of a minor
collection, when every minor heap is empty, so a young continuation was
created by a `perform` after marking started, from a stack that was
running during marking. That stack was a domain's current chain when
roots were marked, was created during marking, or was resumed through
`caml_continuation_use`; in each case its contents are covered. When the
young continuation is promoted it gets the allocation colour, MARKED, so
the major collector never scans it in this cycle.

Because the stack, including its handler closures, has been darkened or
is covered, `Effect.Shallow`'s
[`caml_continuation_use_and_update_handler_noexc`](sym:caml_continuation_use_and_update_handler_noexc)
may overwrite the handlers with plain stores once it owns the stack.
Note [Continuation marking] states the protocol and its wrinkles.

The work of scanning a stack is not reflected in the marking budget:
`caml_darken_cont` credits only the size of the continuation block,
whatever the depth of the stack.

## 10.10 Lifetime of stacks

[`caml_free_stack`](sym:caml_free_stack) is called only in these
situations (Note [Fiber stack lifetime]):

- the computation on a fiber returns or raises to its parent (the
  `caml_runstack` return path in each architecture's `.S` file, and the
  return and exception paths of the bytecode interpreter);
- `caml_try_realloc_stack` has replaced the stack by a larger one;
- a systhread terminates: its current stack is freed
  ([`caml_thread_free_info`](sym:caml_thread_free_info));
- the domain terminates: its current stack and its whole cache are
  freed.

Nothing frees a stack when its continuation becomes unreachable. The
sweeper has no case for `Cont_tag`, and continuations carry no
finaliser. A continuation that is dropped without being continued or
discontinued therefore leaks its stacks: the memory stays allocated
(and counted by `caml_live_stacks_memory`), while the values its frames
referenced become garbage, since nothing scans an unreachable stack.
This is the documented contract: the manual's chapter on effect
handlers states that "not resuming continuations will leak the memory
allocated for the fibers as well as any resources that the suspended
computation may hold", and suggests a `Gc.finalise` that discontinues the
continuation for programs that cannot guarantee resumption.
Discontinuing unwinds the fibers normally, freeing their stacks. The
same holds for `Effect.Shallow.fiber`, which allocates a stack and
returns a continuation before anything has run. The `Effect` module's
own documentation does not mention the leak.

A stack is never freed while a domain is scanning it: to finish, its
fiber must first be resumed, and resumption waits for the scan to end.

## Changes since the paper

- **Stacks outside the heap.** The paper describes fibers as
  "heap-allocated, dynamically resized stack segments". They are
  allocated with `malloc` or `mmap`, outside the OCaml heap, with a
  bounded per-domain cache, and are reached only through continuations
  and current stacks.
- **The fiber lock.** The paper locks the fiber; the code locks the
  continuation with its colour bits (NOT_MARKABLE), and a resuming
  mutator scans the stack itself if no marker has. The mutator side is
  skipped for young continuations and before marking starts
  ([#13580](https://github.com/ocaml/ocaml/pull/13580)).
- **Continuations.** One field and a cyclic parent link
  ([#14469](https://github.com/ocaml/ocaml/pull/14469)); the
  representation postdates the paper.
- **Generational stack scanning** on POWER, RISC-V and ARM64
  ([#13594](https://github.com/ocaml/ocaml/pull/13594)).
- **Unreachable continuations** leak their stacks; the paper does not
  discuss stack reclamation.

## Notes in the source

- Note [Continuation marking] (`runtime/fiber.c`) — why a suspended stack
  must be scanned before it is resumed, and the NOT_MARKABLE lock.
- Note [Fiber stack lifetime] (`runtime/fiber.c`) — what frees a stack,
  and what leaks when a continuation is dropped.
- Note [Generational stack scanning] (`runtime/caml/stack.h`) — the mark
  bit in return addresses and why stopping at a marked frame is sound.
- Note [Roots at the start of marking] (`runtime/major_gc.c`) — how the
  current stacks are scanned when marking starts.
