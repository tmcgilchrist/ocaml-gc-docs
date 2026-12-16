# 11. Compaction

The major heap does not move objects during normal operation, so a
program whose live data shrinks can be left with many pools that each hold
a few live objects. **Compaction** moves the live objects out of such
pools into free slots of other pools of the same size class, rewrites
every pointer to the moved objects, and returns the emptied pools to the
operating system. It runs only when the program calls `Gc.compact`, inside
the stop-the-world section that ends a major cycle, with all domains
working in parallel. Its key trick is to borrow a colour: just after the
colours rotate no object is MARKED, so MARKED can mean "moved".

**Source files:** [`runtime/shared_heap.c`](src:runtime/shared_heap.c)
(the compactor, from [`caml_compact_heap`](sym:caml_compact_heap)),
[`runtime/major_gc.c`](src:runtime/major_gc.c) (where it is called),
[`runtime/gc_ctrl.c`](src:runtime/gc_ctrl.c) (`Gc.compact`).

## History

OCaml 4 had a stop-the-world compactor for its single-threaded heap,
triggered automatically when the estimated free space exceeded
`Gc.control.max_overhead`. The paper's collector was non-moving, and the
paper states that Multicore OCaml does not support compaction, arguing
that the size-segmented allocator tolerates fragmentation well. In OCaml
5.0 and 5.1, `Gc.compact` only finished one major cycle.

Compaction came back in OCaml 5.2 with
[#12193](https://github.com/ocaml/ocaml/pull/12193) ("Re-introduce GC
compaction for shared pools", Sadiq Jaffer and Nick Barnes). The same
change mapped every pool separately, so that pools can be unmapped one by
one. Later changes:

- [#12859](https://github.com/ocaml/ocaml/pull/12859) (5.2): `Gc.compact`
  does a full major collection before compacting;
- [#12850](https://github.com/ocaml/ocaml/pull/12850) (5.2): the statistics
  sampled at the end of the cycle reflect the compaction;
- [#13774](https://github.com/ocaml/ocaml/pull/13774) (5.4): statistics for
  the garbage found in evacuated pools;
- [#14025](https://github.com/ocaml/ocaml/pull/14025) (5.4): a race between
  compaction and domain termination;
- [#14123](https://github.com/ocaml/ocaml/pull/14123) (5.5): an integer
  overflow;
- [#15127](https://github.com/ocaml/ocaml/pull/15127) (5.6): a memory leak
  when a size class has no live block to move.

## When compaction runs

Compaction runs only on request. [`caml_gc_compaction`](sym:caml_gc_compaction),
the primitive behind `Gc.compact`, finishes three major cycles, like
`Gc.full_major`, and asks for compaction at the end of the third:

```c
  for (int i = 0; i < 3; i++) {
    caml_finish_major_cycle(i == 2);
    caml_reset_major_pacing(i == 2);
    result = caml_process_pending_actions_res();
    if (caml_result_is_exception(result)) break;
  }
```

The flag travels through [`caml_finish_major_cycle`](sym:caml_finish_major_cycle)
and the major slice to [`stw_try_cycle_all_domains`](sym:stw_try_cycle_all_domains),
which calls the compactor when the cycle ends. A comment there anticipates
compacting "if the heap overhead is too high" in some future version.
Nothing does so today: every other caller of `caml_finish_major_cycle`
passes 0, ordinary slices pass 0, and `Gc.control.max_overhead` is
documented as unused in OCaml 5. The three cycles make sure that objects
already unreachable when `Gc.compact` was called have been swept by the
time it compacts, so that little garbage takes up space during compaction (see Note [Why
Gc.full_major runs three cycles]).

## Preconditions

[`stw_try_cycle_all_domains`](sym:stw_try_cycle_all_domains) ends a major
cycle (see [Chapter 8](08-major-gc.md)). Every domain runs it, in a
stop-the-world section, and by the time it calls
[`caml_compact_heap`](sym:caml_compact_heap):

1. all minor heaps are empty, so there are no young objects and no
   remembered sets;
2. the colours have rotated, and every domain has finished sweeping in the
   cycle that just ended;
3. every domain has called [`caml_cycle_heap`](sym:caml_cycle_heap), so
   all of its pools are on its `unswept_avail` and `unswept_full` lists,
   its `free.lists` cache is empty, and all orphaned pools have been
   adopted (see [The major heap](07-major-heap.md#orphaned-pools));
4. no orphaned ephemerons remain, because the cycle could not end
   otherwise, and the mark stacks are empty.

The debug runtime checks most of these at the start of the compactor.

The second point gives the compactor a free bit. After the rotation, every
block in a pool is UNMARKED (it was reachable in the cycle that just
ended), GARBAGE (it was not) or free. The pattern that now means MARKED is
the one that meant GARBAGE during the cycle, and all such blocks were
swept. So no block is MARKED, and the compactor uses MARKED to mean
**forwarded**: the block has been copied elsewhere and its field 0 holds
the new address, the **forwarding pointer**.

## The algorithm

Every domain runs [`caml_compact_heap`](sym:caml_compact_heap) on its own
heap, in parallel with the others. A comment in the function compares the
algorithm to Edwards's two-finger compactor. It has four phases, separated
by calls to [`caml_global_barrier`](sym:caml_global_barrier); a barrier
also precedes the first phase.

```text
 all domains:  | evacuate | B | forward | B | release | B | (go on)
 one domain:   | evacuate | B | forward | B | release | B | unmap free list
               B = caml_global_barrier
```

### Phase 1: evacuate

Each domain works through size classes 1 to 31. Within a size class, only
the `unswept_avail` pools take part; a full pool has no free slot to move
objects into, and moving objects out of it is not attempted. The domain:

1. counts, for each pool on the list, its free slots and its UNMARKED
   blocks (in an array obtained with `caml_stat_alloc_noexc`; if that
   fails, the size class is skipped). If the pools hold no UNMARKED block,
   the size class is skipped;
2. walks the list from the front, keeping pools until the free slots of
   the kept pools are at least the number of UNMARKED blocks in the
   remaining pools. The remaining pools are cut off the list: they are
   the **evacuated** pools;
3. for each UNMARKED block of each evacuated pool, takes a free slot from
   the first kept pool (the same free-run code as the allocator, see
   [Free runs](07-major-heap.md#free-runs)), copies the block there, writes
   the new address into field 0 of the old copy and recolours the old
   header MARKED. A kept pool whose last free slot is taken moves to
   `unswept_full`;
4. treats each GARBAGE block of an evacuated pool as swept: it runs the
   finaliser of a custom block and removes the block from the statistics.

```text
 unswept_avail[sz] before:  P1 -> P2 -> P3 -> P4 -> P5
                            \___ kept ___/   \_ evacuated _/
   free slots in P1..P3  >=  UNMARKED blocks in P4..P5

 after phase 1:  unswept_avail[sz]: P1 -> P2 -> P3   (some may move to
                                                       unswept_full)
                 evacuated_pools:   P4, P5  (UNMARKED copies now MARKED,
                                             field 0 = new address)
```

The copy keeps the UNMARKED colour, so the new copy looks like any other
live block. Only free slots are used as destinations; GARBAGE slots in
kept pools stay as they are until the next sweep.

### Phase 2: forward

After a barrier, so that every domain has finished copying, each domain
rewrites every pointer that refers to a MARKED block. The rewriting is done
by [`compact_update_value`](sym:compact_update_value), which replaces a
pointer to a MARKED block by field 0 of that block. It ignores immediates,
NOT_MARKABLE blocks (static data and atoms, which never move) and large
allocations. For a pointer into a closure (an Infix pointer) it finds the
enclosing closure, takes its forwarding pointer and adds the offset back.

Each domain applies it to:

- its roots, through [`caml_do_roots`](sym:caml_do_roots): local roots,
  the current stack and its parents, the stacks of its other systhreads
  (through the root-scanning hook), and its finaliser tables, including
  the values of finalisers that have not yet run;
- its memprof roots and tracked blocks
  ([`caml_memprof_scan_roots`](sym:caml_memprof_scan_roots));
- the fields of every UNMARKED block in its pools, both `unswept_avail` and
  `unswept_full` ([`compact_update_pools`](sym:compact_update_pools)), and
  of every UNMARKED large allocation
  ([`compact_update_block`](sym:compact_update_block));
- its ephemeron lists ([`compact_update_ephe_list`](sym:compact_update_ephe_list)).

One domain also updates the global roots, through
[`caml_scan_global_roots`](sym:caml_scan_global_roots), which covers the
registered global roots (including domain-local storage) and, in native
code, the static data of compiled modules.

The barrier before this phase is required because objects point across
domains: a block owned by one domain may point into a pool that another
domain is evacuating, so no domain may read forwarding pointers until all
domains have written them.

### Phase 3: release

After another barrier, each domain unmaps its evacuated pools with
[`pool_free`](sym:pool_free) and adjusts its statistics. The barrier
ensures that no domain still reads a forwarding pointer in a pool that is
being unmapped.

### Phase 4: the free list

After a last barrier, the first domain in the stop-the-world section takes
the global pool lock, unmaps every pool on the free list of empty pools
(`pool_freelist.free`) and increments
[`caml_compactions_count`](sym:caml_compactions_count), which `Gc.stat`
reports as `compactions`. The other domains go on with the
rest of the cycle end, which takes per-domain statistics samples; these
therefore include the effect of compaction.

## What is not moved, and what is not updated

- **Large allocations** never move. They are allocated with `malloc` and
  have no slot to move into. Their fields are updated.
- **Full pools** are neither sources nor destinations. Their blocks are
  updated.
- **NOT_MARKABLE blocks** (static data, atoms) never move.
- **GARBAGE blocks** in kept and full pools stay where they are, and their
  fields are *not* updated: they may point into unmapped pools until the
  next sweep frees them. This is safe because nothing reads the fields of a
  GARBAGE block. The sweeper reads its header, and the finaliser of a
  custom block sees no OCaml fields.
- **Ephemerons** have `Abstract_tag`, so the walk over the pools does not
  look at their fields. Their keys, data and list links are updated by the
  walk over the domain's ephemeron lists instead. The pointer that leads to
  an ephemeron is updated before the ephemeron itself is read. Accessing
  the fields directly is safe because no minor collection can run.

## Fibers and stacks

A fiber's stack lives outside the major heap and never moves (see
[Fibers](10-fibers.md)). A suspended fiber is reachable through its
continuation block, which is a small pool object and may move like any
other. [`compact_update_block`](sym:compact_update_block) handles a live
continuation (`Cont_tag`) by scanning the stack it points to with
`caml_scan_stack`, which updates the frames and the handler fields of the
stack and of its parents. The running stack of each domain and the stacks
of blocked systhreads are updated as roots. Because the old copy of a moved
continuation is MARKED and the new copy UNMARKED, each stack is scanned
once.

## Cost

Compaction is a long stop-the-world pause on top of three full major
cycles:

- phase 1 makes two passes over the partially full pools of every size
  class, one to count and one to copy;
- phase 2 visits every block in every pool and every large allocation, and
  all roots, so it costs time proportional to the whole major heap;
- the work is divided by domain, not balanced: each domain handles its own
  pools, and the barriers make everyone wait for the domain with the most
  work.

The runtime events `EV_COMPACT`, `EV_COMPACT_EVACUATE`,
`EV_COMPACT_FORWARD` and `EV_COMPACT_RELEASE` time the whole compaction
and its first three phases (see [Observing the GC](12-observing.md)).

## Limitations

- **No automatic trigger.** A long-running program whose heap shrinks must
  call `Gc.compact` itself; otherwise empty pools are kept on the free list
  for reuse and partially full pools are never consolidated.
- **No balancing between domains.** Pools never move from one domain to
  another, so a domain with many sparse pools cannot fill another domain's
  free slots.
- **Choice by list order.** The kept pools are a prefix of the list, not
  the fullest pools. More objects may be copied than necessary, and a
  sparse pool near the front of the list is kept.
- **Garbage left in place.** Objects that died in the last cycle still
  occupy their slots, and full pools are not considered at all, even if
  they are mostly garbage.
- **Large allocations** are not compacted; fragmentation of the `malloc`
  heap is the C library's business.
- **Exceptions.** If a finaliser or signal handler run between the cycles
  raises an exception, `Gc.compact` stops early and raises it, without
  compacting.

## Changes since the paper

- The paper's collector is non-moving and the paper says that compaction
  is not supported. OCaml 5.0 and 5.1 had none; `Gc.compact` finished one
  major cycle.
- Since [#12193](https://github.com/ocaml/ocaml/pull/12193) (OCaml 5.2),
  `Gc.compact` runs a parallel stop-the-world compactor over the pools, at
  the end of the third of three major cycles
  ([#12859](https://github.com/ocaml/ocaml/pull/12859)). Large allocations
  remain non-moving, and there is no automatic trigger.

## Notes in the source

- Note [Compaction] (shared_heap.c) — when it runs, its preconditions, the
  use of MARKED as the forwarding flag, the four phases and their barriers,
  and what is not moved or updated.
- Note [Pool lists and sweeping] (shared_heap.c) — why no block is MARKED
  just after the colours rotate.
- Note [Orphaned pools] (shared_heap.c) — why the global orphan lists are
  empty during compaction.
- Note [Pools and free runs] (shared_heap.c) — the free-run code the
  evacuation phase shares with the allocator.
- Note [Why Gc.full_major runs three cycles] — why `Gc.compact` finishes
  three cycles first.
