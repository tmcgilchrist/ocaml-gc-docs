# 14. A comparison with GHC's non-moving collector

GHC's non-moving collector and the OCaml 5 major collector were designed
at about the same time for similar reasons: low pause times for a
functional language whose young generation is already collected by a
fast copying collector. They reach similar designs by different routes,
and the differences say something about each runtime. This chapter
compares OCaml 5 with the GHC design described in Ben Gamari's design
document *A Concurrent Garbage Collector for the Glasgow Haskell
Compiler* (referred to below as "the GHC design") and in the Notes in
GHC's `rts/sm/NonMoving*.c`. GHC Notes are written in `code font` here,
because they are not part of the OCaml tree.

## 14.1 The shared idea

Both collectors keep a copying, bump-pointer young generation, because
allocation and collection of short-lived objects is the common case in
functional programs. Both manage the old generation with a non-moving
mark-and-sweep collector, because a collector that does not move objects
can trace concurrently with the mutator without a read barrier. Both use
a **snapshot-at-the-beginning** invariant, maintained by a deletion
barrier. The GHC design states it as:

> All objects that were reachable at the time the snapshot was collected
> must have their mark bits set at the end of the mark phase.

This is the guarantee that OCaml's write barrier provides
([Chapter 5](05-write-barrier.md)), and both runtimes rely on it in the
same way: the amount of marking work in a cycle is fixed when the cycle
starts.

## 14.2 Point-by-point

| Aspect | GHC non-moving collector | OCaml 5 |
|---|---|---|
| Young generation | one or more copying generations; objects may *age* in the nursery across collections | one minor heap per domain; every minor collection promotes all live young objects (no aging) |
| Young collection | stop-the-world, parallel over capabilities | stop-the-world, parallel over domains ([Chapter 6](06-minor-gc.md)) |
| Old-generation layout | per-size *sub-allocators* for power-of-two sizes; each owns *segments* of equal-sized blocks with a mark bitmap and an allocation pointer | per-domain *pools* of 4096 words, 32 size classes chosen for at most about 10% waste; no bitmap, the mark state is in each header ([Chapter 7](07-major-heap.md)) |
| Who allocates in the old generation | only the nursery collector (promotion), plus large objects | promotion, plus direct allocation of blocks larger than `Max_young_wosize` and of some runtime objects |
| Mark state | bitmap per segment; two mark *epochs* that flip every cycle, so marks left by the previous cycle need not be reset | two colour bits per header; three colours rotate every cycle, so headers need not be rewritten ([Chapter 8](08-major-gc.md)) |
| Telling new objects from the snapshot | per-segment `AllocPtrSnap`: blocks above it were not allocated at snapshot time | allocation colour: blocks allocated after marking starts are MARKED; blocks allocated during the sweep-only phase are UNMARKED but precede the snapshot |
| Snapshot write barrier | *update remembered set* (`UpdRemSet`) per capability, enabled by a global flag during marking; clean/dirty flags avoid duplicates | the old value is darkened directly onto the domain's mark stack; enabled by testing the GC phase |
| Who marks | a concurrent mark thread, running alongside the mutators | every domain, in incremental slices on its own thread; concurrency comes from other domains' mutators running meanwhile |
| Stacks | marked eagerly at the snapshot, or before a stack chunk is dirtied (`Note [StgStack dirtiness flags and concurrent marking]`) | current stacks are roots at mark start; a suspended fiber's stack is scanned when its continuation is marked or before it is resumed, whichever happens first ([Chapter 10](10-fibers.md)) |
| Sweeping | concurrent sweep of filled segments, which move to *free*, *filled* or *active* lists | each domain sweeps its own pools in slices and on demand when allocating; pools move between *unswept*, *avail* and *full* lists |
| Ending marking | a final stop-the-world *sync* in which mutators flush their update remembered sets (`Note [Sync phase marking budget]`) | global counters of domains with outstanding work; phase changes in short STW sections ([Chapter 8](08-major-gc.md)) |
| Weak references | weak pointers processed during the sync phase (`Note [Weak pointer processing and the non-moving GC]`) | ephemerons with marking rounds across domains, then a cleaning phase ([Chapter 9](09-weak-final-lazy.md)) |
| Indirections | the marker short-cuts indirections and selector thunks, which needs the origin of each pointer on the mark queue | the major marker never short-circuits `Forward` blocks; the minor collector does, under restrictions |
| Compaction | none | explicit, stop-the-world, since 5.2 ([Chapter 11](11-compaction.md)) |
| Pacing | a major collection starts when the old generation has grown by a factor | work is paced continuously against allocation, controlled by `space_overhead` |

## 14.3 Differences worth noticing

**Bitmaps against headers.** GHC keeps mark bits in a side bitmap so that
the allocator and the collector touch different memory. The allocator
owns blocks above `AllocPtrSnap`; the collector owns the bitmap bits
below it. OCaml keeps the mark state in the header and accepts that
markers and the minor collector share header words. The rotating colours
mean that sweeping never has to reset a mark bit. Freeing a block writes
a free header, and a surviving block keeps its MARKED encoding, which
becomes UNMARKED when the colours rotate. GHC's mark epochs (A and B)
play the same role for its bitmaps.

**A mark thread against marking everywhere.** GHC's design adds one
collector thread. OCaml has no collector threads. Every domain does
marking and sweeping in slices, sized from the allocation of all domains
through global counters, so work done by any domain counts for all
(Note [Major GC pacing]). Throughput on a single domain therefore stays
close to OCaml 4, which is one of the paper's goals. The cost is that
marking stops when every domain is idle in a blocking section, apart
from the opportunistic work that domains do while waiting.

**The barrier.** GHC's update remembered set is a buffer that the mark
thread later drains, because the mutator and the marker run on
different threads. In OCaml, the domain that executes the barrier is
also a marker, so the barrier pushes straight onto its own mark stack.
Both are deletion barriers with the same purpose.

**Promotion.** GHC lets objects age in the nursery and promotes only
those that survive enough collections. OCaml 5 promotes everything live
at every minor collection, as OCaml 4 did. This avoids aging machinery
and remembered-set entries between young generations, at the cost of
promoting some objects that die soon after.

**Documentation.** GHC's entry point to the non-moving collector is a
single overview Note, `Note [Non-moving garbage collector]` in
`rts/sm/NonMoving.c`. It summarises the heap structure, allocation, the
snapshot invariant, the collection phases and marking, then lists every
other relevant Note with its file. This book's equivalent in the OCaml
tree is Note [Major GC overview], written to the same pattern.
