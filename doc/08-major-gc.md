# 8. The major collector

The major collector reclaims the major heap. It is a mostly-concurrent,
non-moving, incremental mark-and-sweep collector: every domain does
collection work in short slices between runs of its own mutator, and the
domains stop together only for brief stop-the-world (STW) sections at a
few points in each major cycle. Two ideas make this work with little
synchronisation. First, colours are chosen so that the blocks touched by
marking and those touched by sweeping are disjoint, and their meaning is
rotated at the end of each cycle in constant time. Second, marking is
snapshot-at-the-beginning: once marking has started, the set of blocks
to mark is fixed, so the domains can detect that marking has finished by
counting domains rather than objects.

**Source files:**
[`runtime/major_gc.c`](src:runtime/major_gc.c),
[`runtime/caml/major_gc.h`](src:runtime/caml/major_gc.h),
[`runtime/shared_heap.c`](src:runtime/shared_heap.c) (sweeping, colour
rotation), [`runtime/caml/shared_heap.h`](src:runtime/caml/shared_heap.h),
[`runtime/minor_gc.c`](src:runtime/minor_gc.c) (where marking starts),
[`runtime/memory.c`](src:runtime/memory.c) (the write barrier),
[`runtime/gc_ctrl.c`](src:runtime/gc_ctrl.c) (`Gc.major`,
`Gc.full_major`, `Gc.compact`).

## The design in one page

The design is the one in the paper, which takes its colour scheme from
the Very Concurrent Garbage Collector (VCGC) of [Huelsbergen and
Winterbottom](https://doi.org/10.1145/286860.286878). The collector does not stop the world to switch from marking
to sweeping. Instead, the colour field of each header (see
[Values](02-values.md)) holds one of three colours:

- **UNMARKED**: not yet shown to be live in the current cycle;
- **MARKED**: shown to be live in the current cycle, or allocated after
  marking started;
- **GARBAGE**: found unreachable by the previous cycle, waiting to be
  swept.

Marking turns UNMARKED blocks into MARKED ones, and sweeping turns
GARBAGE blocks into free space. The two sets are disjoint, so a domain can
sweep a pool while another domain marks blocks in the same pool, without
locks. At the end of a cycle the remaining UNMARKED blocks are known to be
unreachable. Instead of visiting them, the collector relabels the colours:
what was called UNMARKED is now called GARBAGE (to be swept in the next
cycle), and what was called MARKED is now UNMARKED (to be proved live
again). The sweep of cycle N therefore frees what cycle N−1 found dead,
while the marking of cycle N decides what cycle N+1 will free.

Work is shared between domains in two different ways. **Marking is
idempotent**: two domains may mark the same block at the same time, and
the result is the same as if one had. The collector makes no attempt to
prevent this, because it is rare and synchronising every mark would cost
more. **Sweeping is disjoint**: each domain sweeps only the pools it owns
(see [The major heap](07-major-heap.md)), so sweeping and allocation in a
pool are always done by the same domain.

Marking is snapshot-at-the-beginning. When marking starts, every domain
**darkens** its roots: to darken a block is to mark it, if it is
UNMARKED, and record its fields for scanning. From then on, the deletion
barrier in [`caml_modify`](sym:caml_modify) darkens the old value of every
field it overwrites (see [The write barrier](05-write-barrier.md)), and
every block allocated or promoted is MARKED. So every block that was
reachable when marking started is eventually marked, and no block
allocated later needs to be. The amount of marking in a cycle is bounded,
which is what makes [termination detection](#termination-detection)
possible.

There is no grey colour. A block that is MARKED but whose fields have not
yet been scanned is represented by an entry on the **mark stack** of the
domain that marked it. Each domain has its own mark stack; domains never
take work from each other's stacks.

The rest of the chapter fills in the details: the colours and their
rotation, the four phases of a cycle and why marking starts late, how
domains agree that a phase has ended, the roots, the marking loop, how
much work a slice does, the end of the cycle, domains that terminate
mid-cycle, and forced collections. Note [Major GC overview] at the top of
[`runtime/major_gc.c`](src:runtime/major_gc.c) is the short version, with
an index of every Note on the memory manager.

## Colours and their rotation

The colour is two bits of the header (`HEADER_COLOR_MASK` in
[`runtime/caml/mlvalues.h`](src:runtime/caml/mlvalues.h)), so there are
four values. One is fixed: **NOT_MARKABLE**
([`NOT_MARKABLE`](sym:NOT_MARKABLE), the bit pattern 3) is never marked or
swept. It is used for blocks outside the heap (static data), for free
slots in pools ([`POOL_FREE_HEADER`](sym:POOL_FREE_HEADER) is a
`No_scan_tag` header with colour NOT_MARKABLE), and, for an instant, as a
lock on a continuation whose stack is being scanned (see
[Fibers](10-fibers.md)). The paper had a fourth rotating colour, Free; the
code has none, because free slots use NOT_MARKABLE and freed large blocks
go back to `malloc`.

The other three bit patterns are assigned to the roles UNMARKED, MARKED and
GARBAGE by the global
[`caml_global_heap_state`](sym:caml_global_heap_state). It starts as
MARKED = 0, UNMARKED = 1, GARBAGE = 2 ("any permutation would work"). It
is written only inside a barrier, by the last domain to arrive, and read
everywhere without synchronisation.

At the end of each cycle,
[`caml_cycle_heap_from_stw_single`](sym:caml_cycle_heap_from_stw_single)
performs the **colour rotation**:

```c
newg.UNMARKED     = oldg.MARKED;
newg.GARBAGE      = oldg.UNMARKED;
newg.MARKED       = oldg.GARBAGE; /* should be empty because
                                     garbage was swept */
```

([`runtime/shared_heap.c`](src:runtime/shared_heap.c#text=newg.UNMARKED     = oldg.MARKED;)).
The meaning of each bit pattern therefore goes round a cycle of three:

```text
  header colour bits   after 0      after 1      after 2      after 3
                       rotations    rotation     rotations    rotations
  00                   MARKED       UNMARKED     GARBAGE      MARKED
  01                   UNMARKED     GARBAGE      MARKED       UNMARKED
  10                   GARBAGE      MARKED       UNMARKED     GARBAGE
  11                   NOT_MARKABLE (fixed)
```

Rotation relabels the whole heap in constant time, and it is correct under
two conditions:

1. No GARBAGE block is left. Otherwise it would become MARKED, which every
   reader takes to mean "live in this cycle". The cycle cannot end before
   every domain has finished sweeping (the counter `num_domains_to_sweep`
   below).
2. No reachable block is UNMARKED. Otherwise it would become GARBAGE and be
   freed while in use. Marking must have terminated.

Because the sets are disjoint, sweeping and marking need no phase change
between them for correctness. A sweeper reading a header while a marker
writes it sees UNMARKED or MARKED, never GARBAGE, and both mean "keep" to
the sweeper (the comment in `large_alloc_sweep` makes this argument).
Markers, conversely, assert that they never see a GARBAGE block: a GARBAGE
block was unreachable at the previous snapshot, so nothing reachable points
to it. Note [Colours and colour rotation] states these invariants at
[`cycle_major_heap_from_stw_single`](sym:cycle_major_heap_from_stw_single).

### Allocation colour

The **allocation colour** is the colour given to new major blocks, both
those allocated directly
([`caml_shared_try_alloc`](sym:caml_shared_try_alloc)) and those promoted
by the minor collector. It is
[`caml_allocation_status`](sym:caml_allocation_status):

```c
return
  caml_marking_started()
  ? caml_global_heap_state.MARKED
  : caml_global_heap_state.UNMARKED;
```

In the paper new blocks were always MARKED. Since mark delay (next section)
they are UNMARKED until marking starts. Neither choice needs
synchronisation with the collector, because the phase changes only while
every domain is stopped.

## Phases

A major cycle passes through four phases, the values of
[`gc_phase_t`](sym:gc_phase_t), held in the global
[`caml_gc_phase`](sym:caml_gc_phase):

- `Phase_sweep_main`: domains sweep; nothing is marked;
- `Phase_sweep_and_mark_main`: domains sweep what is left, mark, and mark
  ephemerons;
- `Phase_mark_final`: values registered with `Gc.finalise` that are still
  UNMARKED are scheduled for finalisation and darkened, which may lead to
  more marking;
- `Phase_sweep_ephe`: marking is over; ephemerons are swept, and values
  registered with `Gc.finalise_last` that are UNMARKED are scheduled.

[`caml_marking_started`](sym:caml_marking_started) is true in every phase
but the first. The phase changes only inside a barrier, written by the
last domain to arrive, so between STW sections all domains see the same
phase. The comment at `caml_gc_phase` names two contexts that may run in
parallel with a phase change and so must not read it: a terminating
domain that has left the STW set, and opportunistic slices (see
[Slices](#slices)).

```text
            cycle end (STW): rotate colours; to_sweep = to_mark = N;
            final_update_first = final_update_last = N; requested = 0
   +-------------------------------------------------------------------+
   |                                                                   |
   v                                                                   |
 +---------------------------+                                         |
 | Phase_sweep_main          |  a domain with sweeping_done, after     |
 |  alloc UNMARKED, no       |  its Idle allowance: requested = 1;     |
 |  barrier darkening        |  next STW minor GC samples requested    |
 +---------------------------+  and runs caml_mark_roots_stw           |
   |                                                                   |
   v                                                                   |
 +---------------------------+                                         |
 | Phase_sweep_and_mark_main |  alloc MARKED, barrier darkens          |
 +---------------------------+                                         |
   |  to_sweep == 0 && to_mark == 0 && ephe done == ephe todo          |
   |  && orphaning_finalisers == 0 && no orphans     [STW, re-check]   |
   v                                                                   |
 +---------------------------+                                         |
 | Phase_mark_final          |  each domain: final_update_first        |
 +---------------------------+                                         |
   |  final_update_first == 0 && to_mark == 0                          |
   |  && ephe done == ephe todo && no orphans        [STW, re-check]   |
   |  to_ephe_sweep = N                                                |
   v                                                                   |
 +---------------------------+                                         |
 | Phase_sweep_ephe          |  each domain: ephe sweep,               |
 +---------------------------+  final_update_last                      |
   |  to_ephe_sweep == 0 && final_update_last == 0                     |
   |  && no orphans                                  [STW, no re-check]|
   +-------------------------------------------------------------------+

  N = domains in the STW section; to_X = num_domains_to_X;
  requested = caml_gc_mark_phase_requested
```

The completion conditions are the functions
[`is_complete_phase_sweep_and_mark_main`](sym:is_complete_phase_sweep_and_mark_main),
[`is_complete_phase_mark_final`](sym:is_complete_phase_mark_final) and
[`is_complete_phase_sweep_ephe`](sym:is_complete_phase_sweep_ephe). The
first two of these transitions are made by
[`stw_try_complete_gc_phase`](sym:stw_try_complete_gc_phase), which makes
at most one transition per STW section (it is an `if`/`else if`), so going
from `Phase_sweep_and_mark_main` to `Phase_sweep_ephe` takes two STW
sections. The last transition is the end of the cycle,
[`stw_cycle_all_domains`](sym:stw_cycle_all_domains), described in
[Ending a cycle](#ending-a-cycle). The ephemeron and finaliser parts of
the later phases are the subject of [Chapter 9](09-weak-final-lazy.md).
Note [Major GC phases and mark delay] sits at the enum.

### Mark delay and the Idle sub-state

In the paper, roots were marked in the same STW section that rotated the
colours, so marking began at once. Since
[#13580](https://github.com/ocaml/ocaml/pull/13580) (OCaml 5.5), each cycle
begins with **mark delay**: the cycle starts in `Phase_sweep_main`, where
domains only sweep, new and promoted blocks are UNMARKED, and the
darkening sites ([`write_barrier`](sym:write_barrier) in `memory.c`,
`caml_array_fill`, the ephemeron accessors in `weak.c`, and
`caml_continuation_use`) all test `caml_marking_started()` and do nothing.

When a domain has finished sweeping its pools, and marking has not
started, it enters the **Idle sub-state**. This is not a phase; it is the
branch of [`major_collection_slice`](sym:major_collection_slice) guarded by
`sweeping_done && !caml_marking_started()`. An idle slice commits
nominal work without doing anything: as much as the collector is behind
(`alloc_counter` − `work_counter`), but no more than is left of the
allowance that ends when the global work counter reaches
[`work_counter_min_before_mark`](sym:work_counter_min_before_mark) (see
[Pacing](#pacing)). When the allowance is used up, it calls
[`request_mark_phase`](sym:request_mark_phase), which sets
[`caml_gc_mark_phase_requested`](sym:caml_gc_mark_phase_requested). The
Idle sub-state was added by
[#14365](https://github.com/ocaml/ocaml/pull/14365) for small heaps.

Marking begins at the next STW minor collection (see
[The minor collector](06-minor-gc.md)). Its leader samples and clears
the flag once, in
[`caml_empty_minor_heap_setup`](sym:caml_empty_minor_heap_setup), so that
all domains agree on whether to mark roots; after promotion, every domain
calls [`caml_mark_roots_stw`](sym:caml_mark_roots_stw), which switches to
`Phase_sweep_and_mark_main` inside a barrier. While the flag is set,
[`caml_request_major_slice`](sym:caml_request_major_slice) also requests a
minor collection, because "beginning the mark phase requires emptying the
minor heap".

Allocating UNMARKED before marking starts is safe because the sweeper
frees only GARBAGE, and because the roots have not been scanned yet: an
UNMARKED block that is still reachable when marking starts is found from
the roots and marked. It is useful because a block allocated or promoted in
the sweep-only window that dies before marking starts is freed at the end
of the same cycle. Under the paper's scheme it would have been MARKED and
would have floated until the end of the next cycle. Taking the snapshot as
late as possible means it contains less garbage. Once marking has started,
new blocks must be MARKED: the roots have been scanned, and a new block
may be reachable only from places the marker has already visited.

Two consequences are easy to miss. A domain created during
`Phase_sweep_main` allocates UNMARKED blocks, so it must take part in
marking: [`caml_init_major_gc`](sym:caml_init_major_gc) increments
`num_domains_to_mark` for it. (The paper says that new domains never have
marking work; that is now true only for domains created after marking
started.) And code that must finish marking or a cycle first forces marking
to start: [`empty_mark_stack`](sym:empty_mark_stack) and
[`stw_finish_major_cycle`](sym:stw_finish_major_cycle) call
`request_mark_phase` and then empty the minor heaps.

## Termination detection

**Termination detection** is how the domains agree that a phase is over.
Each completion condition is a conjunction of global counters, each
counting domains rather than objects. A domain decrements a counter once,
when its own share of some work is done, and records that in a per-domain
flag (`sweeping_done`, `marking_done`, `final_info->updated_first`, ...):

| Counter | Set at | Phase ends at |
|---|---|---|
| [`num_domains_to_sweep`](sym:num_domains_to_sweep) | cycle start, to the number of domains | 0 |
| [`num_domains_to_mark`](sym:num_domains_to_mark) | cycle start, to the number of domains | 0 |
| `ephe_cycle_info.num_domains_done` | 0 at cycle start and at each new ephemeron round | equal to `num_domains_todo` |
| `num_domains_to_final_update_first`, `_last` | cycle start, to the number of domains | 0 |
| `num_domains_to_ephe_sweep` | entry to `Phase_sweep_ephe` | 0 |
| `num_domains_orphaning_finalisers` | 0 | 0 |
| orphaned ephemerons and finalisers ([`no_orphaned_work`](sym:no_orphaned_work)) | | none |

`num_domains_to_sweep` and `num_domains_to_ephe_sweep` only decrease. The
others can go back up. Most importantly,
[`caml_darken`](sym:caml_darken) increments `num_domains_to_mark`, and
clears the domain's `marking_done`, when a domain that had finished
marking darkens an UNMARKED block. That happens through the write barrier,
ephemeron reads and blits, the marking of ephemeron data, the darkening of
`Gc.finalise` values in `Phase_mark_final`, and the scan of a
continuation's stack. A domain whose mark stack is empty can therefore
receive new work at any time while marking is in progress. Even after
`num_domains_to_mark` has reached 0, reading an ephemeron key or finding a
finalisable value can resurrect an UNMARKED block and raise it again.

The paper says the counter "monotonically decreases to 0" in the absence
of ephemerons and weak references. In the code it is not monotonic, so a
domain that observes a complete phase outside a STW section has only a
hint. The protocol, used for the two phase changes within a cycle, is:

1. At the end of a non-opportunistic slice, a domain that sees a complete
   phase requests a STW section (`stw_try_complete_gc_phase`).
2. Inside it, the last domain to reach a barrier evaluates the condition
   again, while every other domain waits at the barrier. No domain is
   running a mutator or a slice, so no work can appear.
3. Every domain acts on that single verdict.

Without the re-check, marking revived between the slice and the STW
section would be ignored, and live blocks would be freed. Without the
barrier, domains could see different answers and some would change phase
while others did not.

The end of the cycle is different: a domain that sees
`is_complete_phase_sweep_ephe()` at the end of a slice runs
[`stw_cycle_all_domains`](sym:stw_cycle_all_domains), which does not
evaluate the condition again; it only asserts, in debug builds, that the
marking, sweeping and ephemeron counters are at their targets. In
`Phase_sweep_ephe` marking cannot revive (see below), so what this leaves
unchecked is orphaned work (see
[Orphaned work](#orphaned-work-and-domain-termination)).

One ordering matters inside [`mark`](sym:runtime/major_gc.c:mark). When a
domain's mark stack runs out, it first starts a new ephemeron round with
[`ephe_next_cycle`](sym:ephe_next_cycle) (the code calls ephemeron rounds
*cycles*), and only then sets `marking_done` and decrements
`num_domains_to_mark`. In the opposite order another domain could see
"everything marked, every domain done with the current round" for a round
that began before the last marking, and end the phase early. As in the
paper's Fig. 7, every domain that empties its stack starts a new round.

`Phase_sweep_ephe`'s condition does not mention `num_domains_to_mark`.
Once marking is over, the ephemeron accessors clean dead keys before
returning them, so a mutator cannot reach an UNMARKED block to darken it
(see Note [Ephemerons and the mutator]); the end of the cycle asserts that
the counter is still 0.

Compared with the paper: Fig. 3 has one counter, `gNumDomsToMark`, and a
single synchronisation per cycle, at its end; Fig. 7 adds ephemeron
rounds, two phases, and the in-barrier re-check for MARK → SWEEP_EPHE only.
The code has an explicit sweep counter (Fig. 3 cycles when marking is done
and does not count sweeping), four phases, counters for finalisers and
orphans, and the re-check on both phase changes within a cycle. A paced cycle needs at
least four STW sections, more when a re-check fails: the minor collection
that starts marking, two phase changes, and the end of the cycle (a forced
cycle does all of them inside one). Note [Termination detection] lists every place
that can bring work back.

## Roots at the start of marking

Marking starts inside a STW minor collection, after promotion, so every
minor heap is empty. This matters because the major collector never
traces young blocks (`caml_darken` ignores them); with no young blocks,
the roots and the major heap account for everything reachable.
[`caml_mark_roots_stw`](sym:caml_mark_roots_stw) then does, on every
domain:

1. In a barrier, the last domain sets `Phase_sweep_and_mark_main`, resets
   `global_roots_status`, records how much work the sweep-only part of the
   cycle took (`latest_sweep_allocs`), and adopts any orphaned ephemerons
   and finalisers, which may contain roots (see
   [Orphaned work](#orphaned-work-and-domain-termination)).
2. The domain moves its live ephemerons to its todo list.
3. One domain, the first to CAS `global_roots_status` from `WAITING` to
   `MARKING`, darkens the **global roots**: the roots registered from C
   with `caml_register_global_root` and its generational variants, and in
   native code the static data of the program's modules
   ([`caml_scan_global_roots`](sym:caml_scan_global_roots)).
4. Each domain darkens its **local roots**
   ([`caml_do_roots`](sym:caml_do_roots)): C local roots, the current
   fiber's stack and saved registers, other systhreads' roots (through
   `caml_scan_roots_hook`), finaliser functions and pending finalisation
   items. It then darkens its statmemprof roots. A domain with no
   ephemerons to examine leaves the ephemeron rounds at once
   (`ephe_todo_list_emptied`).
5. Each domain waits, running opportunistic slices, until
   `global_roots_status` is `MARKED`.

Darkening a root marks the block and pushes its fields on the mark stack;
from then on it is ordinary incremental marking.

Roots are not covered by the deletion barrier. A stack slot, a register
or a C local can be overwritten freely, and so can a registered global
root (`caml_modify_generational_global_root` does not darken the value it
replaces). If a root were overwritten before it was scanned, a block
in the snapshot could be moved into a place the marker had already
scanned and never be marked. Local roots are changed only by their own
domain, so each domain may resume as soon as it has scanned its own. Global
roots can be changed by any domain, so no domain resumes until all of them
have been darkened. The paper said that global roots were marked
"incrementally as part of the regular marking work"; in the code they are
marked by a single domain, in one go, while the others wait. A TODO in
the code calls making this "incremental, parallel, and concurrent"
ambitious.

Stacks of suspended fibers are not roots. A suspended fiber is reachable
only through its continuation, a heap block with `Cont_tag`, whose stack is
scanned when the block is marked; a continuation is darkened before it is
resumed. [Chapter 10](10-fibers.md) and Note [Continuation marking]
explain this. Values registered with `Gc.finalise` or `Gc.finalise_last`
are not roots either (`caml_do_roots` is called with `do_final_val = 0`):
deciding whether they are reachable otherwise is the point of
`Phase_mark_final` (see Note [Finalisers and GC phases]).

Note [Roots at the start of marking] is at `caml_mark_roots_stw`.

## Marking

### The mark stack

A domain's mark stack (Note [Mark stack]) has two parts:

1. the stack proper, a growable array of `mark_entry`, each a range
   `[start, end)` of field addresses inside one block;
2. the **compressed stack**, a set of single field addresses, stored as
   one bit per word in an `addrmap` keyed by `BITS_PER_WORD`-aligned
   chunks of addresses.

Entries name addresses of fields, not their values. A field is read when
its entry is processed, possibly much later. The deletion barrier makes
this sound: if the mutator overwrites a field of a MARKED block, the old
value is darkened, and the new value is either MARKED (allocated after
marking started) or was itself reachable from the snapshot. That is why a
partly scanned range can be pushed back and resumed, and why ranges can be
broken up into single addresses.

[`mark_stack_push_block`](sym:mark_stack_push_block) pushes a block's
fields after the block has been marked. It skips the code pointers at the
start of a closure (`Start_env_closinfo`), and it skips leading fields
that cannot be marked, looking at no more than the first 8, so that small
blocks with no pointers, such as `Some 42`, are never pushed. The skipped
fields are credited as work.

When the stack is full, [`realloc_mark_stack`](sym:realloc_mark_stack)
decides between compressing and growing. If the stack, not counting its
"large" entries (more than `BITS_PER_WORD` fields), is smaller than
1/[`caml_mark_stack_prune_factor`](sym:caml_mark_stack_prune_factor)
(default 32) of the domain's own heap, the stack grows: the part held by
small entries doubles. Otherwise, or if the allocation fails,
[`mark_stack_prune`](sym:mark_stack_prune) moves the small entries into
the compressed stack and keeps the large ones, which are smaller as
ranges. Compression replaced an older overflow scheme in
[#11284](https://github.com/ocaml/ocaml/pull/11284), which also excluded
large entries from the bound. The bound is relative to the domain's own
heap, but a domain marks blocks in every heap, and nothing grows the stack
when compression frees no slot. A domain with a small heap that marks many
large blocks (more than 64 fields on 64-bit platforms) from other domains'
heaps can therefore overflow its mark stack and corrupt memory; this is a
known bug, fixed after 5.5.

The compressed stack is consumed by `mark` when the stack proper is empty,
one chunk at a time, through
[`mark_slice_darken`](sym:mark_slice_darken). The iterator is advanced
before the chunk is processed, because darkening can push, compress and
rebuild the `addrmap`.

### The marking loop

[`do_some_marking`](sym:do_some_marking) is the inner loop. Between the
mark stack and the marking of children sits a 256-entry ring buffer,
[`prefetch_buffer_t`](sym:prefetch_buffer_t)
([#11827](https://github.com/ocaml/ocaml/pull/11827)). Scanning a range
pushes every markable child into the buffer and issues a prefetch for its
header and first fields; the child is examined only later, when it is
popped. The loop keeps at least 64 entries in the buffer while there is
other work ("fill mode") and drains it when the stack is empty or the
budget is spent. Each iteration does one of three things:

1. If the buffer is above its waterline, pop a block. Skip it unless it is
   UNMARKED. Otherwise mark it and either charge it (no fields to scan) or
   start scanning its fields.
2. Else, if the budget is spent or the stack is empty, switch the buffer
   to drain mode, or stop if it is already draining.
3. Else pop a range from the mark stack.

A range that is not finished, because the budget ran out or the buffer
filled, is pushed back. `caml_prefetch` is a prefetch with intent to
write, since the block's header will be written if it is UNMARKED.
`mark_slice_darken` repeats the same logic for
the compressed stack, without the buffer.

[`mark`](sym:runtime/major_gc.c:mark) wraps the loop: it runs
`do_some_marking`, then the compressed stack, and, when both are empty,
does the end-of-marking step described under
[Termination detection](#termination-detection).

### Scanning rules

- A pointer to an `Infix_tag` block (a function inside a set of mutually
  recursive closures) is redirected to the enclosing `Closure_tag` block
  before anything else.
- `Closure_tag` blocks are scanned from the start of their environment;
  the code pointers and arity information before it are charged as work
  but not read.
- Blocks with tags at or above `No_scan_tag` (strings, floats, float
  arrays, custom and abstract blocks) are marked and charged their size
  without being scanned.
- A `Cont_tag` block (a continuation) is passed to
  [`caml_darken_cont`](sym:caml_darken_cont), which takes it from UNMARKED
  to NOT_MARKABLE by CAS, scans the fiber's stack with `caml_darken`, and
  publishes MARKED with a release store. Others who meet the continuation
  meanwhile spin until they see MARKED. [Chapter 10](10-fibers.md) and
  Note [Continuation marking] cover this.
- `Lazy_tag`, `Forcing_tag` and `Forward_tag` blocks are scanned like any
  other block. Marking never short-circuits a `Forward_tag` block, unlike
  OCaml 4's major collector: only the minor collector and the ephemeron
  code, when it examines keys (`ephe_mark`, `caml_ephe_clean`), do (see
  [Chapter 9](09-weak-final-lazy.md)). The marking of
  lazy headers is special, below.
- Fields are read with `volatile_load_uninstrumented`, to hide from
  ThreadSanitizer a race with `caml_modify` that the design accepts.

### Lazy values

The tag and colour of a block share one header word. Forcing a lazy value
changes its tag while other domains may be marking it: `Lazy_tag` becomes
`Forcing_tag`, and then `Forward_tag`, or `Lazy_tag` again if the thunk
raised. The mutator makes each change with a CAS on the whole header, in
[`obj_update_tag`](sym:obj_update_tag). If a marker stored a colour into a
header it had read before such a change, it would write the old tag back.
A lost `Lazy` → `Forcing` change leaves a `Lazy` block whose closure has
already been replaced by `()`, which a second force would call. A lost
`Forcing` → `Forward` change makes every later force raise
`Lazy.Undefined`.

So the marking loop ([`do_some_marking`](sym:do_some_marking), and
[`mark_slice_darken`](sym:mark_slice_darken), which duplicates it) uses a
CAS for headers with tag `Lazy_tag` or `Forcing_tag`, and on failure
re-reads the header and tries again with the new tag. The mutator's CAS
also fails if only the colour changed, and retries. For other tags no
mutator writes the header of a major block, and racing markers write the
same value, so a relaxed store is enough.
[`caml_darken`](sym:caml_darken), used for roots and by the write
barrier, does not take this precaution: it writes MARKED with a relaxed
store whatever the tag, so a tag change that races with it can be lost.
This is a known bug, fixed after 5.5. The paper already described the
CAS. Note [Marking lazy values] is next to the marking code.

## Slices

A slice is a call to
[`major_collection_slice`](sym:major_collection_slice). In order, it:

1. computes its target (see [Pacing](#pacing));
2. sweeps, if the domain has not finished sweeping;
3. runs the Idle sub-state, if sweeping is done and marking has not
   started;
4. marks, if marking has started and the domain's marking is not done;
5. outside opportunistic slices, once marking has started: updates
   finalisers in `Phase_mark_final` and `Phase_sweep_ephe`, adopts
   orphaned work, marks or sweeps ephemerons, and tries to change phase,
   returning to step 4, if budget remains, after a phase change or when
   new marking appears;
6. outside opportunistic slices: tries to end the cycle.

Each step that does work loops over chunks from
[`get_major_slice_work`](sym:get_major_slice_work) and reports what it did
with [`commit_major_slice_work`](sym:commit_major_slice_work). The
finaliser updates are not budgeted: "until it is made incremental, don't
gate it on available work", because domains that do not allocate must
still do them for the phase to advance.

### Triggers

A slice runs when:

- **A domain has used half of its minor heap.** The allocation trigger
  `young_trigger` is set to the middle of the minor heap after each minor
  collection. The first domain to cross it in a minor cycle advances the
  global `caml_major_slice_epoch` and interrupts all domains
  ([`advance_global_major_slice_epoch`](sym:advance_global_major_slice_epoch)).
  In [`caml_poll_gc_work`](sym:caml_poll_gc_work), every domain whose own
  epoch is behind runs a slice. So each domain does about one automatic
  slice per minor cycle of the whole program, whether or not it allocates
  ([#11750](https://github.com/ocaml/ocaml/pull/11750)). A domain that has
  not reached half of its minor heap but has been asked for a minor
  collection also advances the epoch.
- **A lot is allocated directly in the major heap.** `caml_alloc_shr`
  requests a slice on all domains when the domain's direct allocation
  exceeds a fifth of its minor heap size.
- **Custom blocks hold many external resources.**
  [`caml_adjust_gc_speed`](sym:caml_adjust_gc_speed) requests a slice on
  all domains when the accumulated ratio exceeds 0.2.
- **The program asks.** `Gc.major_slice n` runs a slice of `n` units, or a
  computed slice for `n = 0`.
- **A domain is waiting.** See opportunistic slices, below.

A request for a slice on all domains sets `requested_global_major_slice`;
the next poll runs a slice and then an asynchronous STW request whose
callback just sets `requested_major_slice` on every domain. The request is
cancelled if the requesting domain's own slice reaches the target.
[Allocation](04-allocation.md) describes how these requests reach a poll.

### Slice modes

A slice runs in one of three **slice modes**:

- **Interruptible** (automatic slices): `get_major_slice_work` returns 0 as
  soon as an interrupt is pending for the domain, typically a STW request,
  and the slice ends early and is rescheduled. This keeps STW latency low.
- **Uninterruptible** (`Gc.major_slice`, forced cycles).
- **Opportunistic**: a short slice run by a domain that would otherwise
  spin. [`caml_do_opportunistic_major_slice`](sym:caml_do_opportunistic_major_slice)
  runs one, with a budget of `Major_slice_work_min` (512), while the domain
  waits for others to enter a minor collection and while it waits for them
  to finish one; `caml_mark_roots_stw` runs them, with a budget of 1000,
  while waiting for the global roots. Opportunistic slices may run while
  another domain is inside a barrier, so they skip the finaliser, ephemeron
  and phase-change steps, and do not log the phase. The paper also lists
  `Domain.cpu_relax` as a source of opportunistic work; in the code it only
  handles interrupts.

## Pacing

**Pacing** decides how much work each slice does, so that a cycle finishes
before the heap grows past the overhead set by `space_overhead`
([`caml_percent_free`](sym:caml_percent_free), written *o* below, default
120). The model is in
[`update_major_slice_work`](sym:update_major_slice_work), and summarised
in Note [Major GC pacing].

### Work units and the two counters

GC work is measured in **work units**, which are roughly words:

- marking: one per field scanned, one per header marked, the whole size
  of a block that is not scanned, the code part of a closure, the size of
  a continuation;
- sweeping: the size of every pool slot that survives
  ([`pool_sweep`](sym:pool_sweep)), with garbage and free slots costing
  nothing, and the size of every large block examined;
- ephemeron sweeping: nothing for a dead ephemeron, the size of each live
  one;
- idle: nominal units, committed without doing anything.

Two global counters, [`alloc_counter`](sym:alloc_counter) and
[`work_counter`](sym:work_counter), are kept in work units. They wrap
around and are compared with `diffmod`. At the start of every slice,
`update_major_slice_work` converts the domain's allocation since its
previous slice into work and adds it to `alloc_counter`; it also adds to
`work_counter` the work done outside slices (darkening by the write
barrier, and sweeping done by the allocator when it adopts pools). Every
chunk of work in a slice is added to `work_counter`.
`alloc_counter − work_counter` is how far the collector is behind.

### The arithmetic

Let *H* be the heap size, in words, of the domain running the slice. The
comment in `update_major_slice_work` assumes a steady state:

```text
  free memory at the start of a cycle  FM = H * o / (100 + o)
  garbage produced per cycle           G  = 2/3 * FM
  marking work per cycle               MW = H * 100 / (100 + o)
  sweeping work per cycle              SW = H
  total work per cycle                 TW = MW + SW
```

A slice that follows the allocation of *A* words must do the fraction
*A* / *G* of a cycle's work, that is *A* · *TW* / *G* units. The code
computes the conversion factor `alloc_ratio` = *TW* · 3(100 + *o*) /
(2 *H o*). Substituting *TW* = *H* (200 + *o*) / (100 + *o*), *H*
cancels:

```text
  work per allocated word = 3 * (200 + o) / (2 * o)

  o = 80   ->  5.25        o = 120  ->  4.0        o = 200  ->  3.0
```

At the default, each word allocated in the major heap (directly or by
promotion) adds four units of debt. With *o* = 120, for example,
*FM* ≈ 0.55 *H*, *G* ≈ 0.36 *H* and *TW* ≈ 1.45 *H*: allocating 0.36 *H*
words generates 1.45 *H* units, one cycle's work.

Two other sources of debt are computed, and the largest of the three is
added to `alloc_counter`:

- **dependent memory**, declared with
  [`caml_alloc_dependent_memory`](sym:caml_alloc_dependent_memory):
  `dependent_allocated / dependent_size` · *TW* · (100 + *o*) / *o*;
- **custom-block resources**, accumulated by `caml_adjust_gc_speed` as the
  sum of `res / max` in `extra_heap_resources`: `extra_heap_resources` ·
  *TW*, so a full cycle's work each time the resources reach their limit.
  When `max` is 0 the limit is
  [`caml_custom_get_max_major`](sym:caml_custom_get_max_major), which is
  two-thirds of `custom_major_ratio` (default 44) percent of the domain's
  heap.

Allocation made inside `Gc.ramp_up` is counted as *suspended* and
excluded; `Gc.ramp_down` resumes it, and it is then charged
([`caml_update_major_allocated_words`](sym:caml_update_major_allocated_words),
[#13300](https://github.com/ocaml/ocaml/pull/13300)).

Because *H* is the calling domain's own heap, *TW* differs between
domains. It cancels out of the allocation term, but not out of the
dependent-memory and custom terms or the catch-up threshold below.

### Slice targets and budgets

An automatic slice, or `Gc.major_slice 0`, sets its **slice target** to
the current `alloc_counter` and works until `work_counter` reaches it. The
counters are global, so work done by any domain moves every domain
towards its target. A domain that allocates heavily does not have to pay
alone for its allocation: idle domains, which still run one slice per
minor cycle, pay part of it
([#11903](https://github.com/ocaml/ocaml/pull/11903), fixing
[#11589](https://github.com/ocaml/ocaml/issues/11589), in which the GC
fell behind when some domains were idle). A slice with an explicit size
(`Gc.major_slice n` with *n* > 0, opportunistic slices, forced cycles)
gets a **slice budget** of that many units instead.

[`get_major_slice_work`](sym:get_major_slice_work) returns the larger of
the remaining distance to the target and the remaining budget, capped at
[`Chunk_size`](sym:Chunk_size) (0x4000) units. Each step of the slice asks
for a chunk, does it, and commits it, until the answer is not positive.

### Corrections

- **Catch-up.** If `alloc_counter` is ahead by more than 2 *TW*,
  `work_counter` is advanced so that the lag is exactly *TW*. The comment
  calls this "a band-aid for general GC pacing problems revealed by the
  mark-delay changes": it forgives debt and never adds work.
- **Idle allowance.** At each cycle start
  `work_counter_min_before_mark` is set to `work_counter` plus
  [`caml_small_heap_limit`](sym:caml_small_heap_limit) (default
  `Small_heap_limit_def`, 262144 units, tunable as the
  `small_heap_limit` tweak). An idle slice commits no more work than the
  collector is behind, so on a heap whose sweep takes less work than that,
  marking waits until the program has allocated enough to generate the
  difference: up to 64 Ki words at the default *o*. The documentation of
  `space_overhead` in `stdlib/gc.mli` describes the effect on small heaps.
- **Reset after synchronous collections.**
  [`caml_reset_major_pacing`](sym:caml_reset_major_pacing), called after
  `Gc.major`, `Gc.full_major` and `Gc.compact`, sets both counters to the
  larger of the two, so that debt run up before a forced collection is
  not paid again afterwards
  ([#13736](https://github.com/ocaml/ocaml/pull/13736)). It also sets
  `work_counter_min_before_mark` to the new counter value plus the larger
  of `caml_small_heap_limit` and `latest_sweep_allocs`, the latter scaled
  by (100 + *o*)/100 after the last cycle of `Gc.full_major` or
  `Gc.compact`.

The sweep cost is not what the model assumes. *TW* includes *SW* = *H*,
but `pool_sweep` charges only for the slots that survive. A pool full of
garbage is swept for nothing, and `caml_sweep` keeps going while its
budget is positive, so one slice can sweep much more than its nominal
budget. A return of zero work from `caml_sweep` therefore really does mean
"nothing left to sweep", which is how a slice decides that the domain has
finished sweeping.

## Ending a cycle

At the end of each non-opportunistic slice, a domain that sees the last
phase complete loops on `stw_cycle_all_domains`, run on all domains,
until the cycle counter
[`caml_major_cycles_completed`](sym:caml_major_cycles_completed) changes,
whichever domain ended the cycle. As described under
[Termination detection](#termination-detection), the condition is not
evaluated again inside the section. In the STW section every domain does
the following (Note [Ending a major cycle]):

1. **Statmemprof.** `caml_memprof_after_major_gc` updates the profiler's
   tables of tracked blocks (see Note [Memprof tracked blocks are weak]).
2. **Minor collection.** A full STW minor collection, without a major
   slice. The phase is still `Phase_sweep_ephe`, so promoted blocks are
   MARKED and survive the rotation as UNMARKED.
3. **Rotation.** In a barrier, the last domain runs
   [`cycle_major_heap_from_stw_single`](sym:cycle_major_heap_from_stw_single):
   rotate the colours; increment `caml_major_cycles_completed`; optionally
   log the previous cycle's measured space overhead; reset
   `num_domains_to_sweep`, `num_domains_to_mark`, the ephemeron round
   counters and both final-update counters; set
   `Phase_sweep_main`; record `work_counter_at_sweep_start` and set
   `work_counter_min_before_mark`; clear `caml_gc_mark_phase_requested`;
   and free code fragments that were unregistered during the cycle.
4. **Verification.** With `OCAMLRUNPARAM=V=1`,
   [`caml_verify_heap_from_stw`](sym:caml_verify_heap_from_stw) checks
   that every block reachable from the domain's roots and the global roots
   is now UNMARKED, followed by a barrier.
5. **Pools.** [`caml_cycle_heap`](sym:caml_cycle_heap) moves the domain's
   pools and large blocks back to its unswept lists; the first domain to
   get there also adopts orphaned heaps (see Note [Orphaned pools]).
6. **Compaction**, if requested by `Gc.compact` (see
   [Compaction](11-compaction.md)).
7. **Bookkeeping.** Sample statistics; reset `sweeping_done`,
   `marking_done` and the finaliser flags of the domain.
8. **Final barrier**, so that no mutator resumes before every domain has
   finished.

This STW section marks nothing. In the paper, `cycleHeap` also marked
each domain's non-incremental roots before the mutators resumed; with mark
delay, root marking moved to the minor collection that starts marking.

## A cycle on two domains

```text
        STW            STW (minor GC)          STW         STW         STW
        cycle end      marking starts          phase       phase       cycle end
        |              |                       |           |           |
 D0  ===|=s=s=s=i=i=i==|=r=m=m===m====m==m=====|==f========|==e========|===
 D1  ===|=s=s=s=s=s=s==|=r=s=s=m===m=m====m====|=f=========|=e=========|===
        |              |                       |           |           |
 phase  | sweep_main   | sweep_and_mark_main   | mark_final| sweep_ephe|
 alloc  | UNMARKED     | MARKED .................................................
 barrier| inactive     | darkens old values .....................................

 = mutator   s sweep   i idle   r roots   m mark (and ephemeron marking)
 f final_update_first   e ephemeron sweep and final_update_last
```

In this picture D0 finishes sweeping first and spends its slices in the
Idle sub-state. When its allowance is used up it requests marking, and the
next minor collection (triggered by either domain) starts it. D1 still
has pools to sweep, and sweeps them during `Phase_sweep_and_mark_main`,
interleaved with marking: the phase cannot end until both domains have
finished sweeping and marking. The phase changes and the end of the cycle
are each requested by whichever domain first sees the condition hold at
the end of one of its slices.

## Orphaned work and domain termination

When a domain terminates
([`caml_domain_terminate`](sym:caml_domain_terminate); see
[Domains](03-domains.md)), it loops until both its sweeping and its
marking are finished: it finishes sweeping, empties the minor heaps,
finishes marking (forcing marking to start if needed), and hands over its
ephemerons and finalisers. That can create new marking, hence the loop.
Then it gives away its pools and large blocks. The things handed over are
**orphaned work**, and taking them over is **adoption**.

- **Ephemerons** ([`caml_orphan_ephemerons`](sym:caml_orphan_ephemerons))
  are first brought to a state that needs no more ephemeron work in this
  cycle. During ephemeron marking, every ephemeron on the domain's todo
  list, with its data, is forced alive (`EPHE_MARK_FORCE_ALIVE`); during
  `Phase_sweep_ephe`, the todo list is swept completely. The live list is
  then appended to a global orphan list.
- **Finalisers** ([`caml_orphan_finalisers`](sym:caml_orphan_finalisers))
  are handed over only in `Phase_sweep_main` or
  `Phase_sweep_and_mark_main`; in a later phase the domain first finishes
  the cycle. While it is doing so, `num_domains_orphaning_finalisers` is
  non-zero, which stops `Phase_sweep_and_mark_main` from ending. The
  domain then decrements the final-update counters it has not decremented
  yet.
- **Pools and large blocks** go to a global free list; see
  [The major heap](07-major-heap.md) and Note [Orphaned pools].

[`adopt_orphaned_work`](sym:adopt_orphaned_work) runs in every
non-opportunistic slice once marking has started, after the finaliser
updates, and when marking starts. A terminating domain does not adopt in
its slices. The adopter appends the ephemerons to its own live list,
merges the finaliser tables, and, if it had already done its finaliser
updates for this cycle, re-increments the counters so that it does them
again.

Every completion condition requires `no_orphaned_work()`, so orphaned
ephemerons and finalisers are normally adopted in the cycle in which they
were orphaned. That is what lets the ephemerons be orphaned MARKED and
keeps the final-update counters right. The end of the cycle, however, does
not re-check its condition, so a domain that orphans its ephemerons
between the check and the STW section leaves them over the colour
rotation, where they turn UNMARKED. The code allows for this. A domain
terminating in `Phase_sweep_ephe` sweeps its ephemerons before orphaning
them, "in case they stay orphaned until the next GC cycle", and
`caml_mark_roots_stw` adopts whatever is left when the next cycle starts
marking; it checks in debug builds that the orphans are UNMARKED by then,
and the comment there explains why. Finalisers are orphaned only before
the cycle can end. Orphaned pools, by contrast, are adopted only at the
end of a cycle, by the first domain to run `caml_cycle_heap`, or earlier
by an allocator that needs a pool. See Note [Orphaned work never outlives
a cycle] and Note [Domain termination].

The paper says only that a terminating domain sweeps its pages, empties
its mark stack, and leaves its ephemerons on a global list "adopted by one
of the running domains".

## Forced cycles

`Gc.major`, `Gc.full_major` and `Gc.compact` all use
[`caml_finish_major_cycle`](sym:caml_finish_major_cycle). It repeatedly
runs [`stw_finish_major_cycle`](sym:stw_finish_major_cycle) on all
domains until the cycle counter changes. Inside that STW section each
domain requests the mark phase, takes part in a minor collection (which
starts marking if it has not started), and runs uninterruptible slices of
10,000,000 units until the cycle ends. Since the slices run inside a STW
section, phase changes and the end of the cycle happen inline
(`barrier_participants` is passed down), without requesting nested STW
sections.

"Finish" means reaching the end of the *current* cycle, not running a new
one; if the call comes late in a cycle, very little of the heap is traced.

- `Gc.major` ([`gc_major_res`](sym:gc_major_res)) empties the minor heaps,
  finishes the current cycle, resets pacing, and runs pending actions.
- `Gc.full_major` ([`gc_full_major_res`](sym:gc_full_major_res)) finishes
  three cycles, resetting pacing and running pending actions (including
  finalisers) after each.
- `Gc.compact` ([`caml_gc_compaction`](sym:caml_gc_compaction)) does the
  same, asking for compaction in the third cycle's final STW section. There
  is no automatic compaction: the comment at the call says "or, in some
  future version, if the heap overhead is too high".
- `Gc.stat` runs a full major collection first.

Three cycles are needed because a block X that is unreachable when
`Gc.full_major` is called may already be MARKED in the current cycle N, if
it was reachable when N's marking started or was allocated afterwards. X
survives N, and the rotation makes it UNMARKED. In N+1 it is not marked,
and the rotation at the end of N+1 makes it GARBAGE; this is also when
weak references to X are cleared and its finalisers scheduled. N+2 sweeps
it. If N had not started marking when the call was made, X is freed one
cycle earlier. A value with a `Gc.finalise` finaliser is darkened when the
finaliser is scheduled, so that it can be passed to the finaliser, and its
memory needs a further collection; `stdlib/gc.mli` documents this. Note
[Why Gc.full_major runs three cycles] is in
[`runtime/gc_ctrl.c`](src:runtime/gc_ctrl.c).

## Debugging aids

- `OCAMLRUNPARAM=V=1` turns on heap verification
  (`caml_params->verify_heap`). At the end of every cycle,
  `caml_verify_heap_from_stw` checks, from the roots, that every reachable
  block that is not NOT_MARKABLE is UNMARKED (it was MARKED before the
  rotation). When a domain finishes sweeping, `verify_swept` checks the
  free lists, that no GARBAGE is left, and the heap statistics.
- Debug builds check many `CAMLassert`s: markers never see GARBAGE, the
  counters stay consistent with each other, the orphaned ephemerons are
  MARKED, `mark_stack_push_block` only sees MARKED scannable blocks. Freed
  and fresh major blocks are filled with `Debug_free_major`, and
  `Is_markable` asserts that it never meets that value.
- `OCAMLRUNPARAM=v=0x40` prints the pacing computation of every slice;
  `v=0x400`, together with `0x800`, logs the space overhead measured for
  the previous cycle;
  `v=0x800` enables `caml_gc_log`, which logs each slice (with letters for
  its mode and phase), counter adjustments, compression of the mark stack,
  and more.
- Runtime events record spans for slices, marking, sweeping, ephemeron
  work, phase changes and the end of the cycle, and counters for the
  pacing values. See
  [Observing the GC](12-observing.md).

## Changes since the paper

- **Sweep-only phase and mark delay.** The paper marks roots in the STW
  section that ends the previous cycle; the code starts each cycle with
  `Phase_sweep_main` and starts marking at a later minor collection, with
  an empty minor heap ([#13580](https://github.com/ocaml/ocaml/pull/13580),
  5.5). New blocks are UNMARKED before marking starts; the paper always
  allocated MARKED.
- **Idle sub-state** for small heaps
  ([#14365](https://github.com/ocaml/ocaml/pull/14365)).
- **Four phases and at least four STW sections per paced cycle**, where the paper
  says there is "only one synchronisation point". `Phase_mark_final`, for
  `Gc.finalise`, is described in the paper's text but is now a phase of its
  own.
- **Explicit sweep counter.** `num_domains_to_sweep` must reach 0 before
  marking can end; Fig. 3 has no sweep counter.
- **Re-check in a barrier for both phase changes** within a cycle; Fig. 7
  has it only for MARK → SWEEP_EPHE. The end of the cycle has none.
- **Ephemeron rounds**: as in Fig. 7, every domain that finishes marking
  starts a new round, but rounds count only domains with ephemerons to
  examine. See [Chapter 9](09-weak-final-lazy.md).
- **New domains** created before marking starts must mark.
- **Global roots** are darkened by one domain, non-incrementally, while
  the others wait; the paper marks them incrementally.
- **No Free colour**: free slots are NOT_MARKABLE.
- **Mark stack** entries are field ranges, with overflow handled by
  compression ([#11284](https://github.com/ocaml/ocaml/pull/11284)); the
  paper does not discuss overflow.
- **Prefetching** in the marking loop
  ([#11827](https://github.com/ocaml/ocaml/pull/11827)).
- **Pacing** with global `alloc_counter` and `work_counter`
  ([#11903](https://github.com/ocaml/ocaml/pull/11903)), slices decoupled
  from minor collections
  ([#11750](https://github.com/ocaml/ocaml/pull/11750)), catch-up, reset
  after forced collections
  ([#13736](https://github.com/ocaml/ocaml/pull/13736)) and `Gc.ramp_up`
  ([#13300](https://github.com/ocaml/ocaml/pull/13300)). The paper does not
  describe pacing.
- **Lazy CAS** in the marking loop, as the paper describes, but not in
  `caml_darken`.
- **Opportunistic work** happens while waiting in STW sections and for
  global roots, not in `Domain.cpu_relax`.
- **Orphaned ephemerons and finalisers** are put in a phase-neutral
  state and counted; orphaned ephemerons left over the end of a cycle are
  adopted when the next cycle starts marking.

## Open questions

- **Opportunistic slices and the phase.** The comment at `caml_gc_phase`
  says opportunistic slices must not read it, and the slice code avoids
  reading it for logging and skips the phase-dependent steps. But an
  opportunistic slice still calls `caml_marking_started()` (to decide
  whether to idle, request marking or mark), and `request_mark_phase` and
  `caml_opportunistic_major_work_available` read it too. Whether these
  reads can overlap a phase change is not argued in the code.
- **The minor collection at the end of the cycle.** Before mark delay,
  roots were marked in the same STW section, which needed an empty minor
  heap. Roots are no longer marked there; heap verification relies on
  there being no young blocks, but the code does not say whether anything
  else still needs the collection.
- **What `latest_sweep_allocs` measures.** It is the advance of
  `work_counter` from the start of the cycle to the start of marking,
  described as the "number of allocations done during the latest sweep
  phase". After a forced cycle that advance includes the jump made by
  `caml_reset_major_pacing`, so its use to size the idle allowance after
  `Gc.full_major` is hard to interpret.
- **Per-domain pacing quantities.** *TW* and the mark stack bound use the
  calling domain's heap; a comment in `realloc_mark_stack` notes the
  consequence for the mark stack, but nothing says whether it is intended for pacing.

## Notes in the source

- Note [Major GC overview] (`runtime/major_gc.c`) — the design in brief
  and an index of all the memory-manager Notes.
- Note [Colours and colour rotation] (`runtime/major_gc.c`) — the four
  colours, why marking and sweeping can overlap, and when rotation is
  correct.
- Note [Major GC phases and mark delay] (`runtime/caml/major_gc.h`) — the
  four phases, the Idle sub-state, and why marking starts late.
- Note [Termination detection] (`runtime/major_gc.c`) — the counters,
  where work can reappear, and the re-check in a barrier.
- Note [Roots at the start of marking] (`runtime/major_gc.c`) — what is
  darkened when marking starts, and why global roots hold everyone up.
- Note [Mark stack] (`runtime/major_gc.c`) — ranges of field addresses,
  compression, and the bound.
- Note [Marking lazy values] (`runtime/major_gc.c`) — the header CAS that
  keeps lazy tag changes from being lost.
- Note [Major GC pacing] (`runtime/major_gc.c`) — the counters, the
  conversion of allocation into work, and the corrections.
- Note [Ending a major cycle] (`runtime/major_gc.c`) — the steps of the
  final STW section.
- Note [Orphaned work never outlives a cycle] (`runtime/major_gc.c`) —
  how terminating domains hand over ephemerons and finalisers.
- Note [Why Gc.full_major runs three cycles] (`runtime/gc_ctrl.c`) — why
  one forced cycle is not enough.
- Note [Write barrier] (`runtime/memory.c`) — the deletion barrier that
  keeps the snapshot.
- Note [Continuation marking] (`runtime/fiber.c`) — continuations, their
  NOT_MARKABLE lock, and why fibers are not roots.
- Note [Ephemeron marking rounds] (`runtime/caml/weak.h`) and Note
  [Ephemerons and the mutator] (`runtime/weak.c`) — ephemerons during
  marking and after it.
- Note [Finalisers and GC phases] (`runtime/finalise.c`) — what `Phase_mark_final` and
  `Phase_sweep_ephe` do with finalisers.
- Note [Pool lists and sweeping] and Note [Orphaned pools]
  (`runtime/shared_heap.c`) — what sweeping does to pools, and the pools
  of terminated domains.
