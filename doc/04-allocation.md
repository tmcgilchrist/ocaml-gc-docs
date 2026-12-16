# 4. Allocation and the minor heap

Every domain allocates small blocks by bumping a pointer down through
its own region of the minor heap. The fast path is a subtraction, a
comparison and a branch, as in OCaml 4. Two things are new. First, the
minor heaps of all domains sit inside one contiguous address range, so
"is this pointer young?" is a single range test that holds across
domains. Second, the allocation limit that the fast path compares
against doubles as the domain's interrupt word: raising it makes the
next allocation, or the next compiler-inserted poll, enter the runtime.
That one comparison is how a domain notices that its minor heap is full,
that it should run a major slice, that statmemprof wants a sample, or
that another domain is waiting for it in a stop-the-world section.

**Source files:**
[`runtime/caml/domain_state.tbl`](src:runtime/caml/domain_state.tbl),
[`runtime/domain.c`](src:runtime/domain.c),
[`runtime/caml/address_class.h`](src:runtime/caml/address_class.h),
[`runtime/caml/memory.h`](src:runtime/caml/memory.h),
[`runtime/alloc.c`](src:runtime/alloc.c),
[`runtime/memory.c`](src:runtime/memory.c),
[`runtime/minor_gc.c`](src:runtime/minor_gc.c),
[`runtime/signals_nat.c`](src:runtime/signals_nat.c),
[`runtime/amd64.S`](src:runtime/amd64.S),
[`runtime/interp.c`](src:runtime/interp.c),
[`asmcomp/cmm_helpers.ml`](src:asmcomp/cmm_helpers.ml),
[`asmcomp/comballoc.ml`](src:asmcomp/comballoc.ml),
[`asmcomp/amd64/emit.mlp`](src:asmcomp/amd64/emit.mlp),
[`asmcomp/polling.ml`](src:asmcomp/polling.ml).

## The minor heaps reservation

The minor heap of OCaml 5 is three nested address ranges, described by
Note [minor heap layout] in `domain.c`:

- The **minor heaps reservation** is one range of virtual address space,
  reserved (not committed) at start-up for the minor heaps of all
  domains. Its size is
  [`caml_minor_heap_max_wsz`](sym:caml_minor_heap_max_wsz) words times
  `max_domains`, and its bounds are the globals
  [`caml_minor_heaps_start`](sym:runtime/domain.c:caml_minor_heaps_start)
  and [`caml_minor_heaps_end`](sym:runtime/domain.c:caml_minor_heaps_end).
- Each domain slot `i` owns a **minor heap reservation**: the `i`-th
  slice of the minor heaps reservation, of `caml_minor_heap_max_wsz`
  words
  ([`reserve_minor_heaps_reservation_from_stw_single`](sym:reserve_minor_heaps_reservation_from_stw_single)).
- A running domain commits an **arena** at the bottom of its minor heap
  reservation: the memory it actually allocates in, of
  [`minor_heap_wsz`](sym:minor_heap_wsz) words, bounded by `young_start`
  and `young_end`
  ([`allocate_minor_heap_arena`](sym:allocate_minor_heap_arena)).

```text
caml_minor_heaps_start                                caml_minor_heaps_end
|                                                                       |
| slot 0 reservation    | slot 1 reservation    |  ...  | slot N-1       |
|[arena 0]..............|[arena 1]..............|       |................|
 ^young_start ^young_end
   (committed)  (reserved, not committed)

each slot: caml_minor_heap_max_wsz words; N = max_domains
```

The defaults are a 256k-word minor heap
([`Minor_heap_def`](sym:Minor_heap_def), set with the `s` parameter of
`OCAMLRUNPARAM`) and 128 domains on 64-bit platforms, so the minor heaps
reservation is 256 MiB of address space, of which 2 MiB per running
domain is committed. [`caml_init_gc`](sym:caml_init_gc) sets the
per-slot maximum to the initial minor heap size, rounded up to whole
pages and to at least [`Minor_heap_min`](sym:Minor_heap_min) words
([`caml_norm_minor_heap_size`](sym:caml_norm_minor_heap_size)).

Each domain commits its own arena, even when the reservation is rebuilt
inside a stop-the-world section; the code says this "seems important to
get good NUMA behavior" ([`stw_resize_minor_heaps_reservation`](sym:stw_resize_minor_heaps_reservation)).
A terminating domain decommits its arena
([`free_minor_heap_arena`](sym:free_minor_heap_arena)) but keeps its
slot, which the next domain created with the same index reuses.

## Allocation pointers

The per-domain state that drives allocation lives in
`Caml_state` (see [Domains](03-domains.md)), declared in
[`domain_state.tbl`](src:runtime/caml/domain_state.tbl):

| field | meaning |
|---|---|
| [`young_limit`](sym:runtime/caml/domain_state.tbl:young_limit) | allocation limit, and interrupt word (below) |
| [`young_ptr`](sym:young_ptr) | allocation pointer: the header of the most recently allocated block |
| [`young_start`](sym:young_start), [`young_end`](sym:young_end) | bounds of the arena; `young_start <= young_ptr <= young_end` |
| [`young_trigger`](sym:young_trigger) | where the next collection-related trigger lies: the middle of the arena, then `young_start` |
| [`memprof_young_trigger`](sym:memprof_young_trigger) | where the next statmemprof sample lies |

Allocation goes *downwards*. `young_ptr` starts at `young_end` after
every minor collection; allocating a block of `n` words (header
included) subtracts `n` words from `young_ptr` and the new block's
header is at the new `young_ptr`. The check is then a single unsigned
comparison against a lower bound, `young_ptr < young_limit`, and the
value pointer is `young_ptr + 1` word. In C this is
[`Alloc_small_with_reserved`](sym:Alloc_small_with_reserved):

```c
  dom_st->young_ptr -=  Whsize_wosize(wosize);
  if (Caml_check_gc_interrupt(dom_st)) {
    GC(dom_st, wosize);
  }
  Hd_hp (dom_st->young_ptr) =
    Make_header_with_reserved((wosize), (tag), 0, (reserved));
  (result) = Val_hp (dom_st->young_ptr);
```

The header is written with colour 0: colours only matter in the major
heap, and a block gets its major colour when it is promoted (see
[Chapter 6](06-minor-gc.md)).

## Is_young and naked pointers

[`Is_young`](sym:Is_young) is a range test against the whole minor
heaps reservation:

```c
#define Is_young(val) \
  (CAMLassert (Is_block (val)), \
   (char *)(val) < (char *)caml_minor_heaps_end && \
   (char *)(val) > (char *)caml_minor_heaps_start)
```

(The lower bound is strict, which is harmless: a value pointer points one
word past a header, so it never equals the start of the reservation.)

The test is global. A pointer into *another* domain's arena is young
everywhere in the runtime: in the write barrier, in `caml_initialize`,
and in the minor collector. This is what lets a domain hold pointers into
another domain's minor heap, at the price of collecting every minor heap
together; see Note [Pointers between minor heaps] and
[Chapter 6](06-minor-gc.md).

There is no page table. OCaml 4 could ask whether an arbitrary address
was in the heap; in OCaml 5 the compatibility macros
`Is_in_heap_or_young` and `Is_in_value_area` are the constant 1, and a
pointer is classified only as young or not. Every block pointer that is not young is assumed to point just
past a well-formed header: the major GC reads that header and, if the
colour says unmarked, writes a new colour into it
([`caml_darken`](sym:caml_darken)). Recall that a naked pointer is a
pointer from an OCaml value to memory outside the OCaml heap with no
valid header in front of it. With no page table the marker cannot tell
it apart from a pointer to a major block, and would read and overwrite
whatever word precedes it. OCaml 5 therefore forbids naked pointers. The
comment at the top of [`address_class.h`](src:runtime/caml/address_class.h)
lists the three ways to hold an out-of-heap pointer: wrap it in an
`Abstract_tag` or `Custom_tag` block, put a header with colour
`NOT_MARKABLE` in front of it (`Caml_out_of_heap_header`), or tag it as
an integer.

## The native fast path

The native compiler turns a small allocation (at most
[`Max_young_wosize`](sym:Max_young_wosize) = 256 fields) into a `Calloc`
in Cmm; larger blocks call
[`caml_alloc_shr_check_gc`](sym:caml_alloc_shr_check_gc) and fill the
fields with `caml_initialize`
([`make_alloc_generic`](sym:make_alloc_generic)).
[`comballoc.ml`](src:asmcomp/comballoc.ml) then merges consecutive
allocations in a basic block into one allocation of the summed size (at
most `Max_young_wosize + 1` words), so a function that builds three
blocks checks the limit once. Calls and polls stop the merging.

On amd64 the domain state pointer is kept in `%r14` and the allocation
pointer in `%r15`; `young_limit` is the first field of the domain state.
For a combined allocation of `n` bytes the emitter
([`emit.mlp`](src:asmcomp/amd64/emit.mlp#text=| Lop(Ialloc { bytes = n; dbginfo }) ->))
produces:

```text
        sub     $n, %r15          ; young_ptr -= n
        cmp     (%r14), %r15      ; compare with Caml_state->young_limit
        jb      .Lgc              ; below the limit: slow path
.Lret:  lea     8(%r15), %rax     ; result = young_ptr + 1 word
        ...                       ; plain stores of header and fields
        ...
.Lgc:   call    caml_call_gc      ; out of line, at the end of the function
.Lframe:jmp     .Lret
```

The label after the call (`.Lframe`) has a frame descriptor that records
the live registers and the list of the sizes of the combined
allocations. The header and field stores that follow are ordinary
stores with no barrier (see [Chapter 5](05-write-barrier.md)). On arm64
the sequence is the same; an OCaml 5.5 compiler emits, for `a :: l`:

```text
        ldr     x16, [x28, #0]    ; young_limit
        sub     x27, x27, #24     ; young_ptr -= 3 words
        cmp     x27, x16
        b.lo    L107              ; L107: bl caml_call_gc; b L106
L106:   add     x2, x27, #8
```

Functions compiled for size rather than speed instead call
`caml_alloc1`, `caml_alloc2`, `caml_alloc3` or `caml_allocN` in
[`amd64.S`](src:runtime/amd64.S), which do the same comparison and jump
to `caml_call_gc`.

**The slow path.**
[`caml_call_gc`](src:runtime/amd64.S#text=FUNCTION(caml_call_gc)) stores `%r15` back
into `young_ptr`, saves every register into a `gc_regs` bucket (so the
GC can find and update the live values in them), switches to the C
stack and calls
[`caml_garbage_collection`](sym:caml_garbage_collection). That
function issues an acquire fence (in case `young_limit` was raised by
another domain), looks up the frame descriptor of the return address and
reads the allocation sizes. An empty list means the call came from a
poll, and it just runs
[`caml_process_pending_actions`](sym:caml_process_pending_actions).
Otherwise it adds up the sizes and calls
[`caml_alloc_small_dispatch`](sym:caml_alloc_small_dispatch), the slow
path shared by OCaml and C allocation. That function:

1. undoes the speculative decrement of `young_ptr`;
2. in a loop, handles whatever raised the limit: from OCaml it runs
   *all* pending actions, including signal handlers, finalisers and
   memprof callbacks, which may raise; from C only the non-delayable ones
   (stop-the-world requests and GC requests, through
   [`caml_handle_gc_interrupt`](sym:caml_handle_gc_interrupt)). If the
   block now fits above `young_start` it leaves the loop; otherwise it
   calls [`caml_poll_gc_work`](sym:caml_poll_gc_work), which (at the
   latest on the second round) requests and runs a minor collection;
3. redoes the allocation;
4. if the new `young_ptr` is below `memprof_young_trigger`, calls
   statmemprof to sample the block (or, for an untracked allocation, only
   moves the trigger).

Only generated code may call `caml_garbage_collection`: it can run OCaml
callbacks, and with systhreads those can switch threads, which arbitrary
C code calling an allocation function may not be ready for (comment above
`caml_garbage_collection`).

## Allocation from C

C code allocates small blocks with the same macro, through the
[`Alloc_small`](sym:Alloc_small) family in
[`memory.h`](src:runtime/caml/memory.h), or with functions that wrap
it: [`caml_alloc_small`](sym:caml_alloc_small) (fields left
uninitialised), [`caml_alloc`](sym:caml_alloc) (fields set to
`Val_unit` for scannable tags) and `caml_alloc_1` to `caml_alloc_9`,
which copy their arguments into local roots around the slow path. The
slow path is `caml_alloc_small_dispatch` with the flag `CAML_FROM_C`: a
C allocation never runs OCaml code (signal handlers, finalisers,
memprof callbacks); it only sets `action_pending` so they run later.

Blocks larger than `Max_young_wosize` are allocated directly in the
major heap with [`caml_alloc_shr`](sym:caml_alloc_shr), via
[`alloc_shr`](sym:runtime/memory.c:alloc_shr). It takes a free slot from
the domain's shared-heap allocator (see [Chapter 7](07-major-heap.md)),
counts the words as **direct allocation** (allocation in the major heap
that did not go through promotion), and requests a major slice once the
direct allocation counter exceeds a fifth of the minor heap size
(`allocated_words_direct > minor_heap_wsz / 5`). `caml_alloc_shr` never
runs the GC, so the caller can fill the block afterwards; but a fresh major block's fields must be initialised
with `caml_initialize` (or plain stores of values that are not young),
because the block is not young and a young value stored into it must be
recorded (see [Chapter 5](05-write-barrier.md)). The native compiler's
`caml_alloc_shr_check_gc` polls *before* allocating, so that no GC is
pending, and fills the fields with `Val_unit`; the compiled code then
stores the real values with `caml_initialize`, which never runs the GC.

## Bytecode

The interpreter uses `Alloc_small` too, with a GC hook (`Enter_gc` in
[`interp.c`](src:runtime/interp.c)) that saves `accu`, `env` and `pc`
on the stack and passes `CAML_FROM_CAML`, so bytecode allocations, like
native ones, may run OCaml callbacks. `MAKEBLOCK` with more than
`Max_young_wosize` fields uses `caml_alloc_shr` and `caml_initialize`.
Bytecode polls with `Caml_check_gc_interrupt` at the `CHECK_SIGNALS`
and `POPTRAP` instructions, and after each C call it re-raises
`young_limit` if `action_pending` is set
([`caml_update_young_limit_after_c_call`](sym:caml_update_young_limit_after_c_call)).

## One comparison, four triggers

`young_limit` is not simply `young_start`. It is set to whichever of
several thresholds is reached first, or to `UINTNAT_MAX`, which no
`young_ptr` can be at or above, so that the next check fails at once:

| reason | `young_limit` | set by | handled by |
|---|---|---|---|
| arena full | `young_trigger == young_start` | [`caml_poll_gc_work`](sym:caml_poll_gc_work) | a minor collection |
| half the arena used | `young_trigger` = midpoint | end of each minor collection | `caml_poll_gc_work` advances the major slice epoch |
| statmemprof sample due | `memprof_young_trigger` | [`caml_memprof_set_trigger`](sym:caml_memprof_set_trigger) | `caml_alloc_small_dispatch` samples the block |
| asynchronous request | `UINTNAT_MAX` | any thread | `caml_handle_gc_interrupt` or pending actions |

The **half-arena trigger** decouples major slices from minor
collections ([#11750](https://github.com/ocaml/ocaml/pull/11750),
5.1). When a domain has filled half its arena,
[`advance_global_major_slice_epoch`](sym:advance_global_major_slice_epoch)
sets the global
[`caml_major_slice_epoch`](sym:caml_major_slice_epoch) to the current
minor collection count. If this domain is the first to do so in this
minor cycle, it interrupts all domains, and each one, at its next
`caml_poll_gc_work`, sees that its own epoch is behind and runs a major
slice. The domain then lowers its `young_trigger` to `young_start`, so
the next trigger is a full arena. The test in `caml_poll_gc_work` fires
when a block of `Max_young_wosize` words would no longer fit above the
trigger, not when the trigger is passed exactly.

**Interrupts.** Another domain interrupts this one by storing
`UINTNAT_MAX` into its `young_limit` with release order
([`interrupt_domain`](sym:interrupt_domain), called from
[`caml_send_interrupt`](sym:caml_send_interrupt) for stop-the-world
requests and from
[`caml_interrupt_all_signal_safe`](sym:caml_interrupt_all_signal_safe)
for signals and the major slice epoch). The domain interrupts itself
with a relaxed store when it requests its own collection
([`caml_request_minor_gc`](sym:caml_request_minor_gc),
[`caml_request_major_slice`](sym:caml_request_major_slice)) or, on
return from C, when `action_pending` is set; the latter is done in
assembly in native code (`RET_FROM_C_CALL` in
[`amd64.S`](src:runtime/amd64.S)).

**Resetting the limit.** Every value other than `UINTNAT_MAX` is written
by the domain itself, in
[`caml_reset_young_limit`](sym:caml_reset_young_limit):

```c
  value *trigger = dom_st->young_trigger > dom_st->memprof_young_trigger ?
          dom_st->young_trigger : dom_st->memprof_young_trigger;
  ...
  atomic_exchange(&dom_st->young_limit, (uintnat)trigger);
  ...
  if (interruptor_has_pending(&d->interruptor)
      || dom_st->requested_minor_gc
      || dom_st->requested_major_slice
      || dom_st->major_slice_epoch < atomic_load (&caml_major_slice_epoch)) {
    interrupt_domain_local(dom_st);
  }
```

The larger address wins because the heap is filled downwards. The
exchange, rather than a plain store, is what stops an interrupt from
being lost: an interrupter publishes its request before its release
store of `UINTNAT_MAX`, so if the exchange overwrites that store it also
synchronises with it, and the re-check that follows sees the request.
`caml_reset_young_limit` also always sets `action_pending`, so that
delayable actions are looked at after every minor collection or major
slice.

The slow path is what tells the four reasons apart. A minor collection
happens only when `caml_poll_gc_work` finds the full-arena trigger
crossed (fewer than `Max_young_wosize + 1` words left above
`young_start`) or one has been requested; a half-arena trigger, a
memprof sample or an interrupt causes one only if it arrives when the
arena is that full. The protocol is
summarised in Note [Allocation triggers and young_limit]; the interrupt
side, including the backup thread that answers for a domain in a
blocking section, is in [Chapter 3](03-domains.md).

## Polling and safepoints

A domain answers an interrupt only at a safepoint. Allocation points are
safepoints, but a loop that does not allocate would never reach one, and
since a stop-the-world section waits for every domain, one such loop
would stall all the others. Since
[#10039](https://github.com/ocaml/ocaml/pull/10039) (4.13) the native
compiler inserts polls: zero-sized allocations, i.e. a comparison of
`young_ptr` with `young_limit` and a call to `caml_call_gc` if it fails.
The placement is decided in [`polling.ml`](src:asmcomp/polling.ml) and
documented in Note [Polling and safepoints]:

- **Loops.** [`polled_loops_analysis`](sym:polled_loops_analysis), a
  backward dataflow analysis, marks each loop head (recursive handler in
  Mach) as unsafe if some path from it can go round the loop without an
  allocation, a poll, a return or a tail call. A non-tail call does not
  count, so a loop that only calls functions still gets a poll.
  [`instr_body`](sym:instr_body) adds a poll before each back edge to an
  unsafe loop head.
- **Tail calls.** An infinite execution with a bounded stack must make
  infinitely many tail calls to the current function, to a later
  function of the same compilation unit, or to an unknown function
  (OCaml has no circular module dependencies). These are the
  *potentially recursive tail calls*.
  [`requires_prologue_poll`](sym:requires_prologue_poll) adds a poll to
  the prologue of any function that can reach one without polling or
  allocating; [`Selectgen`](src:asmcomp/selectgen.ml#text=if Polling.requires_prologue_poll ~future_funcnames)
  inserts it.
- **Not polled:** non-tail calls (bounded by the stack), straight-line
  code (bounded by the program), `caml_apply*` and `caml_send*` (assumed
  never to poll), and functions marked `[@poll error]`, which the
  compiler rejects if they contain a poll, an allocation, an OCaml call
  or an allocating C call
  ([#10462](https://github.com/ocaml/ocaml/pull/10462), 4.14).

On amd64 a poll is `cmp (%r14), %r15` followed by `jbe` to an
out-of-line `call caml_call_gc`. At a loop back edge,
[`linearize.ml`](src:asmcomp/linearize.ml#text=absorb any branch after the poll call into the poll call itself)
folds the branch into the poll, so the common case falls through on the
loop branch. A simple summing loop compiles on arm64 to:

```text
L148:   ...                       ; loop body
        ldr     x16, [x28, #0]    ; young_limit
        cmp     x27, x16
        b.hi    L148              ; no request: next iteration
        b       L173              ; L173: bl caml_call_gc; b L148
```

A poll costs a load, a comparison and a branch per iteration.
It does not bound the time to the next safepoint. The guarantee covers
loops and tail-call cycles only: a long run of straight-line code, a deep
non-tail recursion or a long-running C call delays every stop-the-world
section by its whole duration. C code that runs for a long time without
allocating must call
[`caml_process_pending_actions`](sym:caml_process_pending_actions) or
release the domain lock (`caml_enter_blocking_section`), so that the
backup thread can answer for it (see [Chapter 3](03-domains.md)).

## Resizing the minor heap

`Gc.set { minor_heap_size }` ends in
[`caml_gc_set`](sym:caml_gc_set), which changes the minor heap last
because doing so empties it:

1. If the new size exceeds the per-slot maximum,
   [`caml_update_minor_heap_max`](sym:caml_update_minor_heap_max) runs
   the stop-the-world section
   [`stw_resize_minor_heaps_reservation`](sym:stw_resize_minor_heaps_reservation)
   until the maximum is large enough. In it every domain empties its
   minor heap, remembers its arena size and frees its arena; the last
   domain to arrive at a barrier unmaps the old reservation and maps a
   new one, possibly at a different address, recomputing every slot.
   Then every domain commits a new arena of its previous size.
   `caml_minor_heaps_start` and `caml_minor_heaps_end` change only at
   start-up and here,
   when no arena exists, so no young pointer can be stranded.
2. If the calling domain's size differs from the new size,
   [`caml_set_minor_heap_size`](sym:caml_set_minor_heap_size) runs a
   minor collection (of all domains) if the caller's arena is not empty,
   then frees and recommits the caller's arena and frees its
   remembered-set tables, outside any stop-the-world section. This is
   safe because the arena is empty and stays empty until the caller
   allocates, so no other domain can point into it.

So the arena size is per domain while the per-slot maximum is global.
`Gc.set` changes the size of the calling domain's arena only; the other
domains keep theirs, and new domains start with the `OCAMLRUNPARAM` size
(`caml_params->init_minor_heap_wsz`), not with the size of the domain
that spawned them. The documentation of `Gc.control` is consistent with
this: it describes the total minor heap as "the sum of the heap sizes of
the active domains". When both steps apply, the caller reallocates its
arena twice, as a `FIXME` in `caml_gc_set` notes.

## Changes since the paper

- **Safepoints.** The paper (§3.4) says polls follow "the algorithm from
  [Feeley 1993](https://doi.org/10.1145/165180.165205)" and bound the number of instructions until a safepoint.
  Upstream OCaml uses the structural placement above
  ([#10039](https://github.com/ocaml/ocaml/pull/10039), 4.13), with no
  instruction counting.
- **Minor heap layout.** The paper's layout (§4.3.2) served the
  concurrent minor collector: a power-of-two-aligned area of
  power-of-two-sized heaps, plus a reserved guard area, with the maximum
  heap size and number of domains fixed at build time (128 domains of
  16 MB, 4 GB reserved), so that a read barrier could test a pointer's
  owner with bit tricks. The concurrent minor collector was
  not adopted ([Chapter 6](06-minor-gc.md)). The reservation now has no
  alignment requirement, is sized from `OCAMLRUNPARAM` (`s` and the
  maximum number of domains) and can be re-made at run time.
- **Naked pointers** were deprecated in 4.11
  ([#9610](https://github.com/ocaml/ocaml/pull/9610)) and are not
  supported since 5.0 ([#10831](https://github.com/ocaml/ocaml/pull/10831)).
- **Major slices** are no longer tied to minor collections: the
  half-arena trigger and the global slice epoch came with
  [#11750](https://github.com/ocaml/ocaml/pull/11750) (5.1).
- **Asynchronous actions** (the delayable / non-delayable split,
  `action_pending`, `CAML_FROM_C` allocations that run no OCaml code)
  were reworked for multicore in 5.0 and 5.2
  ([#11190](https://github.com/ocaml/ocaml/pull/11190),
  [#11307](https://github.com/ocaml/ocaml/pull/11307)).
- **Statmemprof**, absent from 5.0, returned in 5.3
  ([#12923](https://github.com/ocaml/ocaml/pull/12923)) as the
  `memprof_young_trigger` input to `young_limit`.

## Notes in the source

- Note [minor heap layout] (`runtime/domain.c`): the minor heaps
  reservation, per-domain reservations and arenas.
- Note [Allocation triggers and young_limit]
  (`runtime/caml/domain_state.tbl`): the four reasons to fail an
  allocation check, and why no interrupt is lost.
- Note [Polling and safepoints] (`asmcomp/polling.ml`): where the
  compiler inserts polls and why that suffices.
- Note [Pointers between minor heaps] (`runtime/minor_gc.c`): why
  `Is_young` is global and what that costs.
