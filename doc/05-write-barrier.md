# 5. The write barrier and the memory model

Every mutable store of a pointer into a block that is not young goes
through the write barrier, [`caml_modify`](sym:caml_modify) or one of
the atomic primitives. The barrier does two jobs. It records fields of
major (or static) blocks that may point into a minor heap, so that the
next minor collection can find and promote the young blocks they point
to. And while the major GC is marking, it darkens the block that is
being overwritten, which keeps the concurrent marker
snapshot-at-the-beginning correct. Neither job is a safepoint, so the
barrier is a plain C call that never runs the GC. The memory-model work
done by the same store (fences, release stores, publication safety) is
documented at length in Note [MM], Note [MMPS] and Note [MMMOC]; this
chapter summarises it and shows where it meets the barrier.

**Source files:**
[`runtime/memory.c`](src:runtime/memory.c),
[`runtime/caml/minor_gc.h`](src:runtime/caml/minor_gc.h),
[`runtime/minor_gc.c`](src:runtime/minor_gc.c),
[`runtime/major_gc.c`](src:runtime/major_gc.c),
[`runtime/weak.c`](src:runtime/weak.c),
[`asmcomp/cmm_helpers.ml`](src:asmcomp/cmm_helpers.ml),
[`asmcomp/cmmgen.ml`](src:asmcomp/cmmgen.ml),
[`asmcomp/arm64/emit.mlp`](src:asmcomp/arm64/emit.mlp).

## Why OCaml needs a barrier

**The generational half.** A minor collection traces only from the
roots that can point into the minor heaps: stacks, registers, local and
global roots, and the remembered set, the fields of non-young blocks
that may hold a young pointer. It does not scan the major heap. A young
block reachable only through a major block's field is therefore missed
unless that field is in the remembered set: the young block is not
promoted, its memory is reused by the next allocations, and the major
block is left pointing into the middle of unrelated data. The barrier
adds a field to the remembered set whenever it stores a young value into
a non-young block.

**The deletion half.** The major GC marks concurrently with the mutator
(see [Chapter 8](08-major-gc.md)) and is snapshot-at-the-beginning:
it guarantees to mark every block that was reachable at the moment
marking started, plus everything allocated since. Marking starts in a
stop-the-world section of a minor collection, when every minor heap has
just been emptied: each domain darkens its roots
(Note [Roots at the start of marking]) and from then on new and promoted
blocks are allocated already marked
([`caml_allocation_status`](sym:caml_allocation_status)). Roots are not
scanned again during the cycle; the mutator is "black". The mutator can
still break the snapshot. Suppose block `A` has not been scanned yet and
its field `A.f` is the only path to an unmarked block `X`. The mutator
loads `X` from `A.f`, stores it into a field of a block that has already
been scanned (or keeps it on its stack, which will not be scanned
again), and overwrites `A.f`. Now `X` is reachable, but the marker will
never reach it, and it will be swept. A deletion barrier ([Yuasa's
barrier](https://doi.org/10.1016/0164-1212(90)90084-Y)) prevents this: when a pointer is overwritten during marking,
the old target is darkened, i.e. marked and pushed on the current
domain's mark stack ([`caml_darken`](sym:caml_darken)). Any path from the
snapshot that the mutator cuts is thereby preserved at the cut.

This is also why marking starts with empty minor heaps. The snapshot
then contains no young block, so neither young blocks that are
overwritten nor stores into young blocks concern the deletion barrier.
Young blocks matter to the major GC only once they are promoted, and
they are promoted marked.

There is no read barrier: loads from the heap, including `Atomic.get`,
are plain or atomic loads with no GC work. (The paper's concurrent
minor collector needed one; it was not adopted, see
[Chapter 6](06-minor-gc.md).)

## caml_modify step by step

[`caml_modify`](sym:caml_modify)`(fp, val)` reads the old value with a
plain load, runs the barrier, then does the store:

```c
  write_barrier((value)fp, 0, *fp, val);
  atomic_thread_fence(memory_order_acquire);
  atomic_store_release(&Op_atomic_val((value)fp)[0], val);
```

The barrier itself is
[`write_barrier`](sym:write_barrier):

```c
  if (!Is_young(obj)) {
    if (Is_block(old_val)) {
       if (Is_young(old_val)) return;
       if (caml_marking_started())
         caml_darken(Caml_state, old_val, 0);
     }
     if (Is_block_and_young(new_val)) {
       Ref_table_add(&Caml_state->minor_tables->major_ref, Op_val(obj) + field);
     }
   }
```

The order of the tests matters, and each test has a reason:

1. **The block is young: do nothing.** A young block's fields are all
   scanned when it is promoted, so it needs no remembered-set entry, and
   it is not part of the snapshot, so overwriting one of its fields
   deletes no snapshot edge. `Is_young` covers every domain's minor heap
   (see [Chapter 4](04-allocation.md#is_young-and-naked-pointers)), so
   this includes blocks in another domain's minor heap.
2. **The old value is young: return early**, before both the darkening
   and the insertion. The young value was stored into this non-young
   field during the current minor cycle (no young value survives a minor
   collection, and all minor heaps are collected together), and the
   domain that stored it, by `caml_modify`, `caml_initialize` or an
   atomic, recorded the field then. That entry, possibly in *another*
   domain's table, is still pending, and the minor collector will read
   the field's contents at that time, whatever they are by then. So the
   new value needs no entry of its own even if it is young. The old
   value needs no darkening because it is not in the snapshot.
3. **The old value is a major block and marking has started: darken
   it.** [`caml_marking_started`](sym:caml_marking_started) is false
   during the sweep-only phase at the start of each cycle, when there is
   no snapshot yet (Note [Major GC phases and mark delay]). Static data
   and out-of-heap blocks with a `NOT_MARKABLE` header pass this test;
   `caml_darken` looks at their header and leaves them alone, as it
   does for blocks that are already marked.
4. **The new value is young: record the field** in this domain's
   `major_ref` table.

Darkening comes before recording, but nothing depends on that order or
on the barrier running before the store. The barrier is called from
OCaml code as a noalloc C function and contains no safepoint. A minor
collection, a change of GC phase and the end of marking all happen in
stop-the-world sections, which wait for this domain to reach a
safepoint, so none of them can fall between the load of the old value,
the barrier and the store. The atomics below run the barrier *after*
their store for this reason.

**Racing writers.** `caml_modify` is not atomic: two domains can both
read the same old value and then both store. The value stored by the
first is overwritten without ever being seen as an old value, so it is
not darkened. The code does not argue why this is safe; the argument
is that only snapshot edges must be protected. The value at the start of
marking was written before the stop-the-world section that started
marking, so every later read of the field returns it or a newer value.
The store that comes right after it in the field's coherence order was
done by a domain that read the field before storing; by read-write
coherence that read returned the snapshot value, which that domain
therefore darkened. Values written after marking started are not
snapshot edges: they point to blocks that were either reachable when
marking started, and so get marked anyway, or allocated since, and so
are marked or young.

The barrier's contract is summarised in Note [Write barrier].

## caml_initialize

[`caml_initialize`](sym:caml_initialize) fills a field of a fresh
block that is not in the minor heap: a block from `caml_alloc_shr`, or
a field of static data such as a module's globals, which native code
initialises this way. The field held no pointer before (`Val_unit`,
uninitialised memory, or a debug canary; the debug runtime asserts
this), so there is no deletion to record, and `caml_initialize` only
does step 4: plain store, then a remembered-set entry if the field is
not young and the value is. It has no fence either: initialising writes
are published by a later release store (below).

## Atomics

The `Atomic` primitives on pointer values are C functions in
[`memory.c`](src:runtime/memory.c). Each has a fast path for when
[`caml_domain_alone`](sym:caml_domain_alone) holds (a single running
domain, which cannot change while this domain holds its domain lock),
using plain loads and stores.

- [`caml_atomic_exchange_field`](sym:caml_atomic_exchange_field)
  (also `Atomic.set`, which is an exchange that ignores the result)
  does an `atomic_exchange`, with an acquire fence before and a release
  fence after unless the hardware RMW is itself a full barrier, then
  runs `write_barrier` with the value the exchange actually replaced.
  Running the barrier before the store would need the old value in
  advance, which only the RMW can provide atomically.
- [`caml_atomic_cas_field`](sym:caml_atomic_cas_field) runs the
  barrier only if the CAS succeeds, with the expected value as the old
  value, which is the value replaced.
- [`caml_atomic_fetch_add_field`](sym:caml_atomic_fetch_add_field) and
  [`caml_atomic_load_field`](sym:caml_atomic_load_field) run no
  barrier: one stores only integers, the other stores nothing.

Running the barrier after the store is safe for the reason given above:
nothing can observe the gap. For the minor GC, the store and the
remembered-set entry are both done before this domain next reaches a
safepoint. For the major GC, the old value is held in a C local
until `caml_darken` runs, and marking cannot finish before this domain
reaches a safepoint.

The native compiler inlines the atomic instruction instead of calling C
when the barrier is known to be a no-op: `Atomic.fetch_and_add` always
([#14575](https://github.com/ocaml/ocaml/pull/14575)), and
`Atomic.exchange` and `Atomic.compare_and_set` when the value is known
to be immediate ([#14980](https://github.com/ocaml/ocaml/pull/14980);
[`translprim.ml`](src:lambda/translprim.ml#text=| Exchange Immediate -> Patomic_exchange)
chooses, [`cmmgen.ml`](src:asmcomp/cmmgen.ml#text=| Patomic_exchange when native_atomics ->)
emits). Both are disabled under ThreadSanitizer.

## Remembered sets

Each domain has three tables, in
[`struct caml_minor_tables`](sym:caml_minor_tables) at
`Caml_state->minor_tables`:

| table | entry | added by |
|---|---|---|
| `major_ref` ([`caml_ref_table`](sym:caml_ref_table)) | address of a field outside the minor heaps that may hold a young value | `write_barrier`, `caml_initialize` |
| `ephe_ref` ([`caml_ephe_ref_table`](sym:caml_ephe_ref_table)) | ephemeron and field offset whose key or data may be young | [`ephe_write_barrier`](sym:ephe_write_barrier) and ephemeron cleaning in [`weak.c`](src:runtime/weak.c) |
| `custom` ([`caml_custom_table`](sym:caml_custom_table)) | young custom block with a finaliser or out-of-heap resources | `alloc_custom_gen` in [`custom.c`](src:runtime/custom.c) |

Only `major_ref` is a remembered set in the classical sense. Ephemeron
fields are kept apart because the minor collector must not simply treat
them as strong roots (see [Chapter 9](09-weak-final-lazy.md)), and the
ephemeron barrier has no deletion half (reading an ephemeron darkens
instead). The custom table lets the minor collector finalise dead custom
blocks and account for the resources of promoted ones.

All three share one layout,
[`CAML_TABLE_STRUCT`](sym:CAML_TABLE_STRUCT): `base`, `ptr` (next
free entry), `threshold`, `limit`, `end`, and `size` and `reserve`
counts. The inline insertion (`Ref_table_add` and friends) only
compares `ptr` with `limit`; when they meet it calls
[`realloc_generic_table`](sym:realloc_generic_table):

1. On first use it allocates `minor_heap_wsz / 8` entries plus a
   reserve of 256.
2. When `ptr` reaches `threshold` it does *not* grow the table: it moves
   `limit` to `end`, making the reserve available, and requests a minor
   collection. The barrier cannot collect by itself (it may be running
   in the middle of runtime code), so the request is served at the next
   safepoint.
3. Only if the reserve also fills up before that safepoint does it double
   the table with `caml_stat_resize_noexc`.

A minor collection empties every domain's tables (`ptr = base`,
`limit = threshold`) and keeps the memory; changing a domain's arena size with `Gc.set`
frees them. Entries are not deduplicated: the same field can be recorded many
times, by several domains. That is harmless, since once a field has been
processed it no longer holds a young value and later entries for it do
nothing. How the tables of all domains are split between the domains
that take part in a minor collection is described in
[Chapter 6](06-minor-gc.md) and Note [Minor GC overview].

## What the native compiler emits

[`cmm_helpers.ml`](src:asmcomp/cmm_helpers.ml#text=let assignment_kind)
decides, for each field store, between three forms, according to whether
the type of the stored value (hence of the field) admits pointers:

| store | may be a pointer | immediate |
|---|---|---|
| assignment (`<-`, `:=`, `Array.set`) | `caml_modify` | plain store |
| initialisation of a heap or static block | `caml_initialize` | plain store |
| initialisation of a fresh minor block | plain store | plain store |

The last row is the common case: the fields of a block built by
`Calloc` are written by stores with no barrier and no fence, right after
the allocation (see [Chapter 4](04-allocation.md#the-native-fast-path)).
The block is young, nobody else can see it yet, and so no barrier is
needed. Static and large blocks (more than `Max_young_wosize` fields)
are not young, hence `caml_initialize`.

`caml_modify` and `caml_initialize` are called as noalloc external
functions (`Cextcall(..., false)`): the call switches to the C stack but
records no frame descriptor, and is not a safepoint. With a 5.7.0+dev
arm64 compiler, `r.x <- v` for a pointer field and `r.n <- v` for an
integer field become:

```text
        mov     x19, sp           ; r.x <- v
        ldr     x16, [x28, 64]    ; C stack pointer from Caml_state
        mov     sp, x16
        bl      _caml_modify
        mov     sp, x19

        stlur   x1, [x0, #8]      ; r.n <- v: store-release
```

The plain store for an immediate assignment still has to respect the
memory model (next section). The emitters order it after earlier loads:

| architecture | assignment of an immediate |
|---|---|
| amd64, s390x | plain store (the hardware orders it) |
| arm64 | `stlr` / `stlur` store-release, or `dmb ishld; str` with `-fbarrier-store` |
| POWER | `lwsync` before the store |
| RISC-V | `fence r, w` before the store |

([`emit_store_word_with_barrier`](sym:emit_store_word_with_barrier) on
arm64; `store_needs_lwsync` on POWER.) Initialising stores never get a
barrier.

Bytecode uses the same C functions: `SETFIELD` and friends call
`caml_modify`, large `MAKEBLOCK` calls `caml_initialize`
([`interp.c`](src:runtime/interp.c)).

## The memory model

OCaml 5 implements the memory model of Dolan, Sivaramakrishnan and
Madhavapeddy, ["Bounding Data Races in Space and Time"](https://doi.org/10.1145/3192366.3192421) (PLDI 2018), in
which data races have defined behaviour. The comments in
[`memory.c`](src:runtime/memory.c) explain how; this section only
points to them.

- **Note [MM]** shows that mapping OCaml non-atomic accesses to C11
  relaxed accesses and OCaml atomics to C11 SC atomics is too weak, and
  gives the mapping actually used. Non-atomic loads are relaxed loads
  (free). A non-atomic store is an acquire fence followed by a release
  store, which is what the end of `caml_modify` does: the fence upgrades
  the preceding relaxed loads to acquire loads, and the store-release
  orders the store after them. Atomic read-modify-writes get an acquire
  fence before and a release fence after, except on AArch64 when they
  run as LSE instructions, which are already full ordering points
  (`Rmw_is_full_barrier`,
  [#14936](https://github.com/ocaml/ocaml/pull/14936)). On amd64 all
  these fences compile to nothing.
- **Note [MMPS]** explains **publication safety**: a domain that
  obtains a pointer to a new block through a racy read must see the
  block's initialising writes. The only ways to publish a block are
  `Domain.spawn` and a store to a mutable field, i.e. `caml_modify` (or
  an atomic). Its release store orders the initialising writes before
  the publication, and the address dependency from loading the pointer
  to loading a field through it orders the reader's side. This is why
  the initialising stores above can be plain, and also what makes it
  safe for one domain to follow a pointer into another domain's minor
  heap. The argument relies on address dependencies, which C11 does not
  model.
- **Note [MMMOC]** covers C code (stubs and the runtime) that accesses
  the OCaml heap: there is no formal model for the mix; `Field` uses
  `volatile` accesses as in the Linux kernel's memory model.

The write barrier and the memory model meet in one place: the deletion
barrier reads the old value with a plain load. Under the argument for
racing writers above, that is enough.

## Changes since the paper

- **Barrier design.** The paper (§3.1) describes the same
  combination: a Yuasa deletion barrier that darkens the old value
  during marking, plus a remembered set of major-to-minor pointers.
  That is still the design.
- **No read barrier.** The paper's concurrent minor collector (§4.3)
  needed a read barrier and rewrote remembered sets on promotion; only
  the stop-the-world parallel minor collector (§4.4) was adopted, so
  loads have no barrier and the remembered set is simply processed by
  all domains together.
- **Mark delay.** Since [#13580](https://github.com/ocaml/ocaml/pull/13580)
  (5.5) each cycle starts with a sweep-only phase; the barrier darkens
  only once `caml_marking_started()` is true, and marking starts inside
  a minor collection.
- **Atomic record fields** ([#13404](https://github.com/ocaml/ocaml/pull/13404),
  5.4) generalised the atomics to `caml_atomic_*_field`, each with the
  write barrier.
- **Inline atomics** when no barrier is needed
  ([#14575](https://github.com/ocaml/ocaml/pull/14575),
  5.6, and [#14980](https://github.com/ocaml/ocaml/pull/14980), in the
  development version 5.7).
- **Memory-model code generation.** arm64 uses a store-release for
  mutable stores instead of `dmb ishld; str`
  ([#13262](https://github.com/ocaml/ocaml/pull/13262), first on macOS
  in 5.4, then by default in 5.6 with
  [#14922](https://github.com/ocaml/ocaml/pull/14922)); RMW fences are
  dropped under LSE ([#14936](https://github.com/ocaml/ocaml/pull/14936),
  5.7 development). The C-side discipline was documented in
  [#12473](https://github.com/ocaml/ocaml/pull/12473) (5.2), and
  `&Field(v, i)` became `volatile value *` in 5.0
  ([#11255](https://github.com/ocaml/ocaml/pull/11255)).

## Notes in the source

- Note [Write barrier] (`runtime/memory.c`): the two halves of the
  barrier, the order of its tests, and why the atomics may run it after
  the store.
- Note [MM] (`runtime/memory.c`): how OCaml's memory model is mapped to
  C11 and to hardware fences.
- Note [MMPS] (`runtime/memory.c`): publication safety of initialising
  writes.
- Note [MMMOC] (`runtime/memory.c`): mixing the OCaml and C memory
  models.
- Note [Major GC phases and mark delay] (`runtime/caml/major_gc.h`):
  when `caml_marking_started()` becomes true.
- Note [Pointers between minor heaps] (`runtime/minor_gc.c`): why the
  early return on a young old value may rely on another domain's table.
