# 6. The minor collector

The minor collector empties the minor heaps of all domains at once. When any domain needs a minor collection, every domain stops in a stop-the-world section, and all of them promote live young blocks into the major heap in parallel. Two ideas make this work. First, a header-based promotion protocol lets several domains race to promote the same block and still agree on a single copy. Second, a barrier at the end of the collection ensures that no domain reuses its minor heap while another domain may still hold a pointer into it. Because every minor heap is emptied in every collection, a domain may point freely into another domain's minor heap, and the C API needs no read barrier.

**Source files:** [`runtime/minor_gc.c`](src:runtime/minor_gc.c), [`runtime/caml/minor_gc.h`](src:runtime/caml/minor_gc.h); the STW machinery and GC polling in [`runtime/domain.c`](src:runtime/domain.c); root scanning in [`runtime/roots.c`](src:runtime/roots.c), [`runtime/globroots.c`](src:runtime/globroots.c) and [`runtime/fiber.c`](src:runtime/fiber.c); post-collection bookkeeping in [`runtime/finalise.c`](src:runtime/finalise.c), [`runtime/weak.c`](src:runtime/weak.c) and [`runtime/memprof.c`](src:runtime/memprof.c).

Terms used from earlier chapters: the minor heap of a domain lives in its **arena**, a committed segment of the single minor heaps reservation (see Note [minor heap layout] and [Allocation](04-allocation.md)); each domain's remembered set is the table [`major_ref`](sym:caml_minor_tables) filled by the write barrier (see [The write barrier](05-write-barrier.md)); STW sections are described in [Domains](03-domains.md).

## Why a stop-the-world parallel collector

The ICFP 2020 paper describes two minor collectors. In the first (§4.3), each domain collects its own minor heap concurrently with the others. To allow that, no domain may hold a pointer into another domain's minor heap. A read barrier on mutable fields detects such a pointer, and the reader then asks the owning domain to promote the object. Reads become safepoints, so C code that reads OCaml fields would have to follow new rules. In the second (§4.4), minor collections are global and stop the world, and pointers between minor heaps are allowed.

Only the second design survives. The paper itself gives the reasons. Making reads safepoints "conflicts with our first requirement" of keeping the C API ("it is likely that every user of the C API will need to update their code"), while "the stop-the-world minor collector outperforms the concurrent minor collector in almost all circumstances, even as we cranked up the number of cores". The read barrier cost both instructions and optimisations in tight loops, and in the parallel benchmarks a domain that read work items from another domain's minor heap sat idle until the owner had promoted them. The concurrent collector was disabled on the multicore development branch in late 2019, and its remains were removed in 2020 and 2021; OCaml 5.0 shipped with only the stop-the-world parallel collector (see [History](13-paper.md)).

The cost is that every minor collection stops every domain, even if only one domain is allocating. There is no way for a domain to collect its minor heap on its own.

## Requesting and entering a minor collection

A domain asks for a minor collection by setting its [`requested_minor_gc`](sym:requested_minor_gc) flag and raising its allocation limit so that it enters the runtime at its next poll (see Note [Allocation triggers and young_limit]). The reasons are:

- its arena is full: [`caml_poll_gc_work`](sym:caml_poll_gc_work) sets the flag when [`young_ptr`](sym:young_ptr) has reached [`young_trigger`](sym:young_trigger) and the trigger is at [`young_start`](sym:young_start). The first time half the arena is used (the trigger is at the midpoint), it schedules a major slice instead and moves the trigger to the start;
- one of its minor tables has crossed its threshold: [`realloc_generic_table`](sym:realloc_generic_table) unlocks the reserve and calls [`caml_request_minor_gc`](sym:caml_request_minor_gc);
- custom blocks with out-of-heap resources have accumulated enough "minor" pressure ([`caml_adjust_minor_gc_speed`](sym:caml_adjust_minor_gc_speed));
- the major GC wants to start marking, which it can only do with empty minor heaps ([`caml_request_major_slice`](sym:caml_request_major_slice), and the sweep-only phase in [`major_collection_slice`](sym:major_collection_slice); see Note [Major GC phases and mark delay]);
- an explicit request: [`caml_minor_collection`](sym:caml_minor_collection), used by `Gc.minor`, by [`caml_set_minor_heap_size`](sym:caml_set_minor_heap_size) and by `Array.make` before it initialises a large major array with young values. [`caml_minor_collection`](sym:caml_minor_collection) is just a request followed by [`caml_handle_gc_interrupt`](sym:caml_handle_gc_interrupt).

Allocation also reaches the collector directly. When a small allocation does not fit, [`caml_alloc_small_dispatch`](sym:caml_alloc_small_dispatch) calls [`caml_poll_gc_work`](sym:caml_poll_gc_work) until there is room.

[`caml_poll_gc_work`](sym:caml_poll_gc_work) acts on the flags. If a minor collection is wanted it calls [`caml_empty_minor_heaps_once`](sym:caml_empty_minor_heaps_once), and then runs a major slice if one is due. A domain that requests a minor collection before its arena is half full also advances the global major-slice epoch ([`advance_global_major_slice_epoch`](sym:advance_global_major_slice_epoch)). Every domain then runs a major slice after the collection, so the major GC keeps pace with the minor GC. Since [#11750](https://github.com/ocaml/ocaml/pull/11750) the major slice runs outside the minor collection's STW section; the handler's name, [`caml_stw_empty_minor_heap_no_major_slice`](sym:caml_stw_empty_minor_heap_no_major_slice), records this.

[`caml_empty_minor_heaps_once`](sym:caml_empty_minor_heaps_once) is a loop:

```c
  uintnat saved_minor_cycle = atomic_load_relaxed(&caml_minor_cycles_started);
  ...
  do {
    caml_try_empty_minor_heap_on_all_domains();
  } while (saved_minor_cycle ==
           atomic_load_relaxed(&caml_minor_cycles_started));
```

(in [`caml_empty_minor_heaps_once`](sym:caml_empty_minor_heaps_once)). [`caml_try_empty_minor_heap_on_all_domains`](sym:caml_try_empty_minor_heap_on_all_domains) asks [`caml_try_run_on_all_domains_with_spin_work`](sym:caml_try_run_on_all_domains_with_spin_work) for a synchronous STW section. It passes the handler [`caml_stw_empty_minor_heap`](sym:caml_stw_empty_minor_heap), the leader setup [`caml_empty_minor_heap_setup`](sym:caml_empty_minor_heap_setup), and [`caml_do_opportunistic_major_slice`](sym:caml_do_opportunistic_major_slice) as work to do while waiting at the entry barrier. If another domain is already leading an STW section, the attempt fails and this domain joins that section as a **participant** (a domain taking part in an STW section) instead. The loop ends as soon as *any* minor collection has started since the call, whoever led it. The counter [`caml_minor_cycles_started`](sym:caml_minor_cycles_started) is incremented by the first participant at the start of each handler. The minor collections run inside a major-cycle STW section increment it too, so they also satisfy the loop.

[`caml_empty_minor_heap_setup`](sym:caml_empty_minor_heap_setup) runs on the leader alone, after it has claimed the STW section and before it interrupts the other domains. It does three things:

- it reads and clears [`caml_gc_mark_phase_requested`](sym:caml_gc_mark_phase_requested) exactly once, into a variable on the leader's stack whose address is passed to every participant. All participants therefore agree on whether this collection starts marking, which matters because [`caml_mark_roots_stw`](sym:caml_mark_roots_stw) contains barriers that every participant must reach;
- it increments [`caml_minor_collections_count`](sym:caml_minor_collections_count), the source of `Gc.stat`'s `minor_collections`;
- it resets [`minor_gc_end_barrier`](sym:minor_gc_end_barrier).

Each participant copies the mark request into a local variable before it reaches the end barrier. After that barrier the leader may finish its handler and return, and the variable on its stack goes away.

Two other STW sections empty the minor heaps from inside their own handler: the end of a major cycle ([`stw_try_cycle_all_domains`](sym:stw_try_cycle_all_domains) and [`stw_finish_major_cycle`](sym:stw_finish_major_cycle)) and resizing the minor heaps reservation ([`stw_resize_minor_heaps_reservation`](sym:stw_resize_minor_heaps_reservation)). They call [`caml_empty_minor_heap_no_major_slice_from_stw`](sym:caml_empty_minor_heap_no_major_slice_from_stw), which runs the setup on the last domain to reach a global barrier (into a static variable) and then the same handler.

## The handler, step by step

Every participant runs [`caml_stw_empty_minor_heap_no_major_slice`](sym:caml_stw_empty_minor_heap_no_major_slice) with the list of participants. The bulk of it is [`caml_empty_minor_heap_promote`](sym:caml_empty_minor_heap_promote), which promotes everything reachable from the roots in the following order:

| # | Roots | Done by | Code |
|---|---|---|---|
| 1 | Global roots registered from C (generational and non-generational) | the first participant only | [`caml_scan_global_young_roots`](sym:caml_scan_global_young_roots) |
| 2 | Remembered sets of *all* participants, statically split | every participant, one slice of each table | loop in [`caml_empty_minor_heap_promote`](sym:caml_empty_minor_heap_promote) |
| 3 | Values and functions of this domain's `Gc.finalise` finalisers; functions of `Gc.finalise_last` finalisers | each domain, own | [`caml_final_do_young_roots`](sym:caml_final_do_young_roots) |
| 4 | Memprof roots (callbacks' user data and configuration) | each domain, own | [`caml_memprof_scan_roots`](sym:caml_memprof_scan_roots) |
| 5 | First mopup, including this domain's ephemeron table | each domain | [`oldify_mopup`](sym:oldify_mopup) with ephemerons |
| 6 | Local roots: `CAMLparam`/`CAMLlocal` frames, the current fiber's stack and its parents, then (through [`caml_scan_roots_hook`](sym:caml_scan_roots_hook)) the stacks and local roots of this domain's other systhreads | each domain, own | [`caml_do_local_roots`](sym:caml_do_local_roots) |
| 7 | Second mopup, without ephemerons | each domain | [`oldify_mopup`](sym:oldify_mopup) |

Promoting a root means calling [`oldify_one`](sym:oldify_one) on it, which copies the block (if it is young and not yet promoted) and overwrites the root with the address of the copy. To **mopup** is to drain the domain's **todo list** of promoted blocks whose fields have not yet been scanned (described below), promoting what those fields point to, until the list is empty.

Some points about this order:

- **Global roots** are shared by all domains, so only one participant scans them. [`caml_scan_global_young_roots`](sym:caml_scan_global_young_roots) visits the non-generational roots and the generational roots registered since the last minor collection, then moves the latter to the old list. Static data (module globals in native code) is not scanned at all. It is not in the minor heap, so a write of a young value into it goes through the write barrier and is in some remembered set.
- **Remembered sets** are the only work shared between domains. With *n* participants each domain walks all *n* tables, starting with its own, and takes slice *k* of the *k*-th table it visits. Each slice holds `size / n` entries and the last slice also takes the remainder, so the remainders of different tables go to different domains ("this rather odd scheme ... better smoothes the remainder"). The split is static, as in the paper: whatever is reachable from an entry is promoted by the domain that processes the entry, with no work stealing. A table is read by other domains only during the STW section, when its owner is not running its mutator. Entries may repeat across tables, and two domains may promote the same block, which is why promotion needs the protocol below. A domain alone in the section just walks its own table.
- **Finalisers** registered with `Gc.finalise` are promoted unconditionally, value included ("as we want to avoid barriers"). A young value with a `Gc.finalise` finaliser therefore always survives its first minor collection. `Gc.finalise_last` values are not roots: they are examined after the collection (see [Custom blocks and finalisers](#custom-blocks-and-finalisers)).
- **Ephemerons** are processed in the first mopup only, after everything except the local roots. See [Ephemerons at minor GC](#ephemerons-at-minor-gc) for why this is safe.
- **Stacks.** [`caml_do_local_roots`](sym:caml_do_local_roots) scans the C local roots and then the current stack chain with [`caml_scan_stack`](sym:caml_scan_stack). The flags [`oldify_scanning_flags`](sym:oldify_scanning_flags) ask for young values only and for generational scanning, which stops at the first frame already scanned by an earlier minor collection on targets where that is implemented (see Note [Generational stack scanning] and [Fibers](10-fibers.md)). Stacks of suspended fibers are not roots. A suspended fiber is reachable only through a continuation block, and its stack is scanned when that continuation is promoted (see [Promoting one block](#promoting-one-block)).

Under the debug runtime, extra [`caml_global_barrier`](sym:caml_global_barrier) calls check after steps 2 and 5 that every remembered-set entry has been promoted. Release builds have no such barriers, so a domain that finishes its share early goes straight on to its own roots.

After the second mopup, the domain adds its promotion statistics to its heap. It resets its arena: [`young_ptr`](sym:young_ptr) goes back to [`young_end`](sym:young_end), [`young_trigger`](sym:young_trigger) moves to the midpoint, and the memprof trigger and [`young_limit`](sym:runtime/caml/domain_state.tbl:young_limit) are recomputed. It updates its counters and samples its GC statistics ([`caml_collect_gc_stats_sample_stw`](sym:caml_collect_gc_stats_sample_stw), which must happen before any mutator resumes). Finally it arrives at the end barrier ([below](#the-end-barrier-and-what-follows-it)).

## Promoting one block

### oldify_one

[`oldify_one`](sym:oldify_one)`(st, v, p)` promotes `v` and stores the address of its copy into `*p`. Its first argument is the domain's [`oldify_state`](sym:oldify_state), which caches, for the whole collection, the domain, whether the domain is alone, the colour to give copies, the shared heap's fast-allocation data, the todo list and statistics accumulators. The function proceeds as follows:

1. If `v` is not a young block, it stores `v` and returns. [`Is_young`](sym:Is_young) is a range check over the whole minor heaps reservation, so blocks in any domain's arena count as young.
2. It reads the header with [`get_header_val`](sym:get_header_val), which spins while another domain is in the middle of promoting `v`. If the header is [`Promoted_hd`](sym:Promoted_hd), field 0 is the **forwarding pointer** (the address of the copy), and `*p` gets that plus any infix offset. If the header has `Infix_tag`, `v` points inside a closure; the function moves back to the start of the closure, remembers the offset, and looks again.
3. A one-word `Forward_tag` block may be short-circuited ([below](#forward-short-circuiting)).
4. Otherwise [`try_promote`](sym:try_promote) allocates a copy and tries to claim `v`. Only the domain that wins finishes the job:
   - a continuation (`Cont_tag`, one field holding the stack pointer): copy the field and scan the fiber's stack with [`caml_scan_stack`](sym:caml_scan_stack);
   - a block that is not scanned (strings, floats, custom blocks, ...): copy every field;
   - a scannable block of size 1: promote its only field at once, through a `goto` back to the top, so chains of one-field blocks are handled iteratively without using the todo list;
   - a larger scannable block: push it on the todo list.

The todo list costs no extra memory. It is threaded through the blocks themselves, in a way that the comment above [`oldify_state`](sym:oldify_state) describes:

```text
   minor heap (original v)               major heap (copy)
   +-------------------+                 +--------------------------------+
   | Promoted_hd       |                 | header (colour of this cycle)  |
   +-------------------+                 +--------------------------------+
   | field 0: ---------------------------> | field 0: v's original field 0  |
   +-------------------+                 +--------------------------------+
   | field 1           |                 | field 1: next todo entry (a    |
   | field 2 ...       |                 |   minor block) or 0            |
   +-------------------+                 | field 2 ...: closure prefix,   |
                                         |   otherwise not yet written    |
                                         +--------------------------------+
```

[`oldify_mopup`](sym:oldify_mopup) pops the head of the list *before* scanning it, because scanning calls [`oldify_one`](sym:oldify_one), which may push new entries. It promotes the saved field 0. For a closure it restores field 1 from the original and skips the prefix that was already copied. Then it copies or promotes each remaining field from the *minor* original into the copy. Each domain has its own todo list, so the list needs no synchronisation.

### The promotion protocol

Several domains can reach the same young block during one collection. They may process overlapping remembered-set entries, or two domains' blocks may point into the same third arena. Promotion is therefore a small state machine on the block's header (Note [Promotion protocol]):

```text
                     parallel collection
 +-----------------+  CAS (one winner)  +------------------+  release store   +-------------+
 | original header | -----------------> | In_progress_hd   | ---------------> | Promoted_hd |
 | wosize >= 1,    |                    | (header 0 with   |  after a relaxed | (header 0)  |
 | colour 0        |                    | colour bit 0x100)|  field 0 := copy | field 0 =   |
 +-----------------+                    +------------------+                  | copy        |
          |                               ^ losers and readers spin           +-------------+
          |  domain alone: plain stores (header := Promoted_hd, field 0 := copy)    ^
          +-------------------------------------------------------------------------+
```

[`try_promote`](sym:try_promote) does the following:

1. It allocates the copy in the *promoting* domain's part of the major heap. Small sizes use the inlined free-list allocator [`caml_shared_fast_alloc`](sym:caml_shared_fast_alloc); the copy's header keeps the original's tag, size and reserved bits and takes the collection's allocation colour. Other sizes fall back to [`caml_shared_try_alloc`](sym:caml_shared_try_alloc). Failure is fatal ("allocation failure during minor GC").
2. It copies the block's unscannable prefix from field 2 onwards, which for a closure contains the code pointers, the closure information word and every infix header. This happens *before* publication, so that another domain that turns an infix pointer into the closure into a pointer into the copy finds a valid `Infix_tag` header there. Fields 0 and 1 are skipped because they are reserved for the saved field 0 and the todo link. Missing this ordering caused crashes in multi-domain programs ([#14495](https://github.com/ocaml/ocaml/pull/14495)).
3. It publishes the copy:

```c
  if (st->domain_alone) {
    *Hp_val (v) = Promoted_hd;
    Field(v, 0) = result;
  } else {
    if (atomic_compare_exchange_strong(Hp_atomic_val(v), &hd, In_progress_hd)) {
      atomic_store_relaxed(Op_atomic_val(v), result);
      atomic_store_release(Hp_atomic_val(v), Promoted_hd);
    } else {
      (void)spin_on_header(v);
      *Hp_val(result) = Make_header(wosize, Abstract_tag, st->status);
      ...
```

(from [`try_promote`](sym:try_promote)). The CAS compares against the header the domain read in step 2 of [`oldify_one`](sym:oldify_one), so it fails if any other domain has touched the header since. The winner stores the forwarding pointer and then publishes [`Promoted_hd`](sym:Promoted_hd) with a release store. [`get_header_val`](sym:get_header_val) reads headers with an acquire load, so any domain that sees `Promoted_hd` also sees the forwarding pointer and the copied prefix. A loser spins in [`spin_on_header`](sym:spin_on_header) until the header is `Promoted_hd`. It then turns its own copy into an `Abstract_tag` block of the same size, which the major GC will reclaim, and uses the winner's copy.

The two sentinel headers can never be the header of a live minor block. Minor blocks have at least one field (zero-sized blocks are preallocated atoms outside the heap) and are allocated with colour 0, while [`Promoted_hd`](sym:Promoted_hd) is the all-zero header and [`In_progress_hd`](sym:In_progress_hd) is the all-zero header with the lowest colour bit set. Neither has `Infix_tag`.

The fields after the prefix are written later, by the winner alone, in [`oldify_mopup`](sym:oldify_mopup). Other domains are only guaranteed to see them after the end barrier. Before that, other domains use only the copy's address, its header and its prefix; the comment that came with [#14495](https://github.com/ocaml/ocaml/pull/14495) gives major GC marking of an infix pointer as an example.

**Single-domain fast path.** If [`caml_domain_alone`](sym:caml_domain_alone) holds when the collection starts, no other domain can race, and the header and forwarding pointer are written with plain stores. The test is made once per collection and cached in [`oldify_state`](sym:oldify_state). The end barrier is likewise skipped when there is a single participant.

**Faster minor GC.** In 5.7, [#14571](https://github.com/ocaml/ocaml/pull/14571) rewrote this code for speed without changing the protocol. Allocation and publication were merged into [`try_promote`](sym:try_promote). Promoted blocks are allocated inline from the shared heap's free lists, and pool statistics are accumulated in the [`oldify_state`](sym:oldify_state) and added once per collection. [`caml_domain_alone`](sym:caml_domain_alone) and the allocation colour are sampled once per collection rather than once per block. Blocks are dispatched on their tag once, and the mopup prefetches the next todo entry. Previously each promotion called a separate allocation function that updated the domain's allocation counters, and the header update was a separate function that rechecked the header before its CAS. The same PR restricted Forward short-circuiting to one-word blocks.

### Forward short-circuiting

A `Forward_tag` block is the evaluated form of a lazy value: a one-field box around the result (see [Lazy values](09-weak-final-lazy.md)). The minor GC may **short-circuit** it: instead of promoting the box, it promotes the result and stores the result into `*p`, so the box disappears. This is not done when the result's tag is `Forward_tag`, `Lazy_tag`, `Forcing_tag` or `Double_tag`, as the result would then be taken for an unevaluated or evaluated lazy value of the wrong kind. The `Double_tag` case is about flat float arrays: as the comment in [`stdlib/lazy.ml`](src:stdlib/lazy.ml) explains, "`caml_array_make` assumes that only a `float` value can have tag `Double_tag`". In those cases the box is promoted like an ordinary block. If the result has already been promoted, the tag is read from the copy.

Only one-word `Forward_tag` blocks are short-circuited. `Obj.new_block` and unmarshalling can build `Forward_tag` blocks of other sizes, and those are copied as ordinary scannable blocks. The major GC applies the same tag test when it short-circuits ephemeron keys.

### Infix pointers

A pointer to a function in a set of mutually recursive closures points inside a single closure block, just after an `Infix_tag` header whose size field gives the offset back to the start of the block. [`oldify_one`](sym:oldify_one) promotes the whole closure and returns the copy's address plus the offset. Other domains may follow the same infix pointer while the closure is being promoted, so the infix headers must be in the copy before [`Promoted_hd`](sym:Promoted_hd) is published (step 2 above). An ephemeron key that is an infix pointer is never locked; it is promoted like any other key.

## Colour of promoted blocks

Copies get the colour [`caml_allocation_status`](sym:caml_allocation_status)`()` returns at the start of the collection: `MARKED` once the current major cycle has started marking, `UNMARKED` before that (during the sweep-only phase that begins each cycle; see [The major collector](08-major-gc.md)). Losers' discarded copies get the same colour.

During marking, promoted blocks are thus allocated black, like direct major allocations. The major GC's snapshot of roots was taken when marking started, while every minor heap was empty, so a young block cannot be part of that snapshot. Promoting it as `MARKED` means it survives the current cycle without being traced. It also means the major GC does not trace a copy whose fields the promoting domain may still be filling in. For the same reason the write barrier need not darken an overwritten young value.

The collection that starts marking promotes with `UNMARKED`: [`caml_allocation_status`](sym:caml_allocation_status) was sampled before [`caml_mark_roots_stw`](sym:caml_mark_roots_stw) changed the phase. Those copies are part of the heap that marking then traces from the roots, so they are marked if reachable. Before marking, `UNMARKED` copies are safe from the sweeper, which frees only `GARBAGE` blocks (see Note [Colours and colour rotation]).

## Ephemerons at minor GC

Ephemerons are covered in detail in [Weak values, finalisers and lazy values](09-weak-final-lazy.md) and Note [Ephemerons at minor GC]; this is a summary of what the minor collector does.

A domain that stores a young value into an ephemeron records the field in its own **ephemeron reference table** ([`ephe_ref`](sym:caml_minor_tables), entries of type [`caml_ephe_ref_elt`](sym:caml_ephe_ref_elt)). The first mopup walks this table after the remembered sets, finalisers and memprof roots have been promoted:

- **Data fields** that point into any minor heap are promoted unconditionally. Deciding whether the ephemeron and all its keys are live could need several rounds of synchronisation between domains, so the minor GC leaves that question to the major GC.
- **Keys in this domain's own arena** that are not yet promoted and are not infix pointers are **locked**: the field is CASed to the sentinel [`caml_ephe_locked`](sym:caml_ephe_locked) and the old value is kept in the table entry.
- **Other keys**, including young keys in other domains' arenas, are promoted. The new pointer is installed with a CAS whose result is ignored, since another domain may be locking or updating the same field.

Promoting a key or data value can make more blocks reachable, so the mopup repeats until a pass promotes nothing new. Ephemerons are not revisited in the second mopup. This is safe because data was already promoted, and a locked key that the local roots keep alive is simply promoted then. After the end barrier, [`ephe_clean_minor`](sym:ephe_clean_minor) restores each locked key. If the key was promoted, the field gets the forwarding pointer. If not, the key was garbage, and both the key and the ephemeron's data are set to `caml_ephe_none`. Since [#13643](https://github.com/ocaml/ocaml/pull/13643) a young key reachable only from an ephemeron can thus die at a minor collection.

Two details follow from the parallel design. A domain may only lock keys in its own arena, because only there can it test after the barrier whether a block was promoted; other domains reuse their arenas as soon as they resume. And between the barrier and [`ephe_clean_minor`](sym:ephe_clean_minor), other domains may already be running and may read a locked key, so readers spin while a key is `caml_ephe_locked` ([`caml_ephe_await_key`](sym:caml_ephe_await_key)).

## Custom blocks and finalisers

A custom block allocated in the minor heap whose operations have a finaliser, or which declares out-of-heap memory, is recorded in the allocating domain's **custom table** ([`custom`](sym:caml_minor_tables), entries of type [`caml_custom_elt`](sym:caml_custom_elt)). After the end barrier, [`custom_finalize_minor`](sym:custom_finalize_minor) walks the table. For each entry still in the arena it either charges the block's memory to the major GC with [`caml_adjust_gc_speed`](sym:caml_adjust_gc_speed) (if the block was promoted) or calls its `finalize` function (if it died). Dead custom blocks are thus finalised at the minor collection ([#12439](https://github.com/ocaml/ocaml/pull/12439)), and the major GC only pays for the custom blocks that survive. See [Weak values, finalisers and lazy values](09-weak-final-lazy.md) for how the memory charge drives the major GC.

`Gc.finalise` values are roots of the minor collection, as described above. `Gc.finalise_last` values are not. After the barrier, [`caml_final_update_last_minor`](sym:caml_final_update_last_minor) moves the young ones that were not promoted to the list of finalisers to run, and replaces the promoted ones by their copies ([#12001](https://github.com/ocaml/ocaml/pull/12001)). [`caml_empty_minor_heap_domain_clear`](sym:caml_empty_minor_heap_domain_clear) then marks every finaliser entry as old and clears the three minor tables. See Note [Finalisers and GC phases].

Memprof-tracked blocks are treated like `Gc.finalise_last` values. After the barrier, [`caml_memprof_after_minor_gc`](sym:caml_memprof_after_minor_gc) records each young tracked block as promoted or deallocated ([#14057](https://github.com/ocaml/ocaml/pull/14057) moved this after the barrier; see Note [Memprof tracked blocks are weak]).

All this bookkeeping decides whether a block survived by testing [`Promoted_hd`](sym:Promoted_hd) on its header. That answer is final only after the end barrier, because until then another domain processing a shared remembered-set slice may still promote the block.

## The end barrier and what follows it

The **end barrier** [`minor_gc_end_barrier`](sym:minor_gc_end_barrier) separates promotion from everything after it. It is split in two steps. *Arriving* happens after all of the domain's promotion work; the last domain to arrive releases the barrier. *Leaving* waits for the release. The comment above the arrival states the guarantee: every write a domain made before arriving happens-before any domain leaves, but anything after arriving "can potentially race with mutator code". Between the two steps each domain calls the end-of-minor-GC timing hook and emits its runtime-events counters.

While waiting to leave, [`minor_gc_leave_barrier`](sym:minor_gc_leave_barrier) first spins doing opportunistic major work ([`caml_do_opportunistic_major_slice`](sym:caml_do_opportunistic_major_slice)) as long as some is available, then spins a little longer (longer with two participants than with more), and then blocks. With one participant there is no barrier at all.

After leaving, each domain does its own bookkeeping in [`caml_stw_empty_minor_heap_no_major_slice`](sym:caml_stw_empty_minor_heap_no_major_slice):

1. [`ephe_clean_minor`](sym:ephe_clean_minor), if it locked any ephemeron key;
2. [`caml_memprof_after_minor_gc`](sym:caml_memprof_after_minor_gc);
3. [`caml_mark_roots_stw`](sym:caml_mark_roots_stw), if the leader's setup found that marking was requested. "While the minor heap is empty", it switches the major GC to its marking phase and marks the roots (see Note [Roots at the start of marking]). It begins with a global barrier of its own, so no participant resumes before the phase has changed;
4. [`custom_finalize_minor`](sym:custom_finalize_minor);
5. [`caml_final_update_last_minor`](sym:caml_final_update_last_minor);
6. [`caml_empty_minor_heap_domain_clear`](sym:caml_empty_minor_heap_domain_clear). The debug runtime also refills the used part of the arena with a recognisable pattern.

The domain then leaves the STW handler. A domain other than the leader calls [`caml_poll_gc_work`](sym:caml_poll_gc_work) on its way out of [`stw_handler`](sym:stw_handler); the leader returns into the [`caml_poll_gc_work`](sym:caml_poll_gc_work) that started the collection. Either way, a major slice follows if one is due, and the domain resumes its mutator. It may do so while other domains are still in their bookkeeping.

The whole collection, seen from two domains:

```text
   domain A (leader; here participating[0])  domain B
   ---------------------------------------   ---------------------------------------
   allocation reaches young_limit            running OCaml code
   caml_poll_gc_work
   claim STW leadership; leader setup:
     sample mark request, count++, reset
     end barrier
   interrupt B --------------------------->  young_limit raised
   entry barrier: spin doing opportunistic   ... next poll or allocation ...
     major work, then block                  stw_handler: arrive at entry barrier
 ================ all participants have arrived: handler starts =================
   global roots                              |
   A.major_ref slice 0, B.major_ref rest     | B.major_ref slice 0, A.major_ref rest
   own finalisers, memprof roots             | own finalisers, memprof roots
   mopup (+ own ephemerons, lock own keys)   | mopup (+ own ephemerons, lock own keys)
   own local roots, fiber stacks, systhreads | own local roots, fiber stacks, systhreads
   mopup                                     | mopup
   reset arena, sample statistics            | reset arena, sample statistics
   arrive at end barrier                     |   ... still promoting ...
   leave: opportunistic major work, spin,    | arrive at end barrier (last: release)
     block                                   |
 ============= end barrier released: all promotion is complete =================
   ephe_clean_minor, memprof update          | ephe_clean_minor, memprof update
   [caml_mark_roots_stw, if requested]       | [caml_mark_roots_stw, if requested]
   custom finalisation, finalise_last        | custom finalisation, finalise_last
   clear minor tables                        | clear minor tables
   caml_poll_gc_work: major slice if due     | caml_poll_gc_work: major slice if due
   resume OCaml                              | resume OCaml
```

## Pointers between minor heaps

A domain may hold a pointer into another domain's arena, and may store it into its own young blocks or into major blocks (Note [Pointers between minor heaps]). Such a pointer can only travel through shared memory. Its owner A stores it into a major block or static data, which records the field in A's remembered set, and domain B loads it. B may then store it into its own young blocks, which needs no barrier, or into another major field. In the second case the write barrier sees a young new value (for [`Is_young`](sym:Is_young), any arena is young) and records the field in B's remembered set. Overwriting a field that already holds a young pointer records nothing, because that field is already in some domain's remembered set. Pointers from one minor heap to another are never recorded anywhere.

The following invariants make this sound:

1. Minor heaps are only ever collected all together, and every participant's remembered set is scanned. A young block that is reachable at all is promoted, whatever arena it is in. Its copy goes to the major heap of the domain that promoted it, which need not be its owner.
2. Promotions of the same block by different domains are arbitrated by the protocol above, so there is exactly one copy.
3. No domain resumes its mutator, and so no arena is reused, until every participant has arrived at the end barrier. By then every promotion is complete and every recorded reference has been forwarded.
4. Once a domain has left the barrier, no other domain holds a pointer into its arena, but other domains may already be allocating into theirs. Post-barrier bookkeeping may therefore test [`Promoted_hd`](sym:Promoted_hd) only on blocks in its own arena. That is why only own-arena ephemeron keys are locked. Custom blocks and memprof-tracked blocks meet the condition because the domain that allocates them is the one that records them.
5. A terminating domain must take part in a last minor collection while it still participates in STW sections, and may decommit its arena only afterwards ([Domain termination](#domain-termination)).

Publication of the *contents* of a young block to another domain is a memory-model question. It is answered by the release ordering of [`caml_modify`](sym:caml_modify) (see Note [MMPS]).

## Statistics and runtime events

Each minor collection updates these counters:

- [`caml_minor_collections_count`](sym:caml_minor_collections_count) (global, by the leader's setup), reported by `Gc.stat` as `minor_collections`;
- per domain, [`stat_minor_words`](sym:stat_minor_words) (words allocated in the arena since the previous collection) and [`stat_promoted_words`](sym:stat_promoted_words) (words allocated in the major heap by promotion, including losers' discarded copies);
- per-domain pool statistics, through [`caml_shared_add_pool_stats`](sym:caml_shared_add_pool_stats);
- the sampled copy of the domain's statistics that other domains read for `Gc.quick_stat`, through [`caml_collect_gc_stats_sample_stw`](sym:caml_collect_gc_stats_sample_stw). For a terminating domain the sample is cleared instead (see [Observing the GC](12-observing.md)).

The collection emits these runtime-events spans (the names are constants of [`ev_runtime_phase`](sym:ev_runtime_phase)):

| Span | Covers |
|---|---|
| `EV_EMPTY_MINOR` | the whole of [`caml_empty_minor_heaps_once`](sym:caml_empty_minor_heaps_once), including retries |
| `EV_STW_LEADER`, `EV_STW_HANDLER`, `EV_STW_API_BARRIER` | the STW section as led, as joined, and the entry barrier |
| `EV_MINOR` | [`caml_empty_minor_heap_promote`](sym:caml_empty_minor_heap_promote), up to (not including) leaving the end barrier |
| `EV_MINOR_GLOBAL_ROOTS` | global roots (first participant only) |
| `EV_MINOR_REMEMBERED_SET` | remembered sets, finalisers, memprof roots and the first mopup |
| `EV_MINOR_FINALIZERS_OLDIFY`, `EV_MINOR_MEMPROF_ROOTS`, `EV_MINOR_REMEMBERED_SET_PROMOTE` | the last three of these, nested inside it |
| `EV_MINOR_LOCAL_ROOTS`, `EV_MINOR_LOCAL_ROOTS_PROMOTE` | local roots and the second mopup |
| `EV_MINOR_LEAVE_BARRIER` | waiting to leave the end barrier |
| `EV_MINOR_EPHE_CLEAN`, `EV_MINOR_MEMPROF_CLEAN`, `EV_MINOR_FINALIZED`, `EV_MINOR_FINALIZERS_ADMIN`, `EV_MINOR_CLEAR` | the post-barrier steps |

After arriving at the end barrier, each domain emits the counters `EV_C_MINOR_PROMOTED` and `EV_C_MINOR_PROMOTED_WORDS` (what it promoted) and `EV_C_MINOR_ALLOCATED` and `EV_C_MINOR_ALLOCATED_WORDS` (what it had allocated in its arena). The causes of forced collections are counted separately: `EV_C_FORCE_MINOR_ALLOC_SMALL`, `EV_C_FORCE_MINOR_MAKE_VECT`, `EV_C_FORCE_MINOR_SET_MINOR_HEAP_SIZE`, `EV_C_FORCE_MINOR_MEMPROF`, and `EV_C_REQUEST_MINOR_REALLOC_REF_TABLE`, `..._EPHE_REF_TABLE` and `..._CUSTOM_TABLE` when a table crosses its threshold. The timing hooks [`caml_minor_gc_begin_hook`](sym:caml_minor_gc_begin_hook) and [`caml_minor_gc_end_hook`](sym:caml_minor_gc_end_hook) run at the start of promotion and just after arriving at the end barrier. [Observing the GC](12-observing.md) covers these interfaces.

## Domain termination

A terminating domain must not leave pointers into its arena behind, and its remembered set must be processed. [`caml_domain_terminate`](sym:caml_domain_terminate) therefore loops: it finishes sweeping, calls [`caml_empty_minor_heaps_once`](sym:caml_empty_minor_heaps_once) (which "will also join any ongoing STW sections"), finishes marking and orphans its ephemerons and finalisers, and repeats until no new work appears. Then, holding `all_domains_lock` and only if no STW request is pending, it removes itself from the STW participants ([`stop_active_domain`](sym:stop_active_domain)) and only then decommits its arena with [`free_minor_heap_arena`](sym:free_minor_heap_arena), because "the minor heap arena is only valid for STW-participating domains". Freeing the arena earlier would let the next minor collection touch an unmapped arena, and leaving the participant set earlier would let a domain skip a collection while others could still point into its arena. Later, [`caml_free_minor_tables`](sym:caml_free_minor_tables) frees the tables, and asserts that the remembered set is empty. The domain's slot of the reservation stays reserved for the next domain created with the same index. See Note [Domain termination] and [Domains](03-domains.md).

## Changes since the paper

- *Paper §4.3, concurrent minor GC with a read barrier:* not in OCaml 5. There is no read barrier, no promotion on request, and no classification of pointers as own or foreign minor heap. [`Is_young`](sym:Is_young) is a single range check over the reservation, and arenas are not power-of-two aligned.
- *Paper §4.4.1, interrupts and synchronisation:* the same idea, implemented by the general STW mechanism with a leader, futex-based barriers ([#12579](https://github.com/ocaml/ocaml/pull/12579)) and opportunistic major work while waiting.
- *Paper §4.4.2, CAS to an intermediate header, then forwarding pointer, then header 0:* unchanged in substance. The intermediate header is [`In_progress_hd`](sym:In_progress_hd), the forwarding store is relaxed, the final header store is release and header loads are acquire. Losers discard their copy as an abstract block. Closures' unscannable prefixes are copied before publication ([#14495](https://github.com/ocaml/ocaml/pull/14495)). The code was rewritten for speed in [#14571](https://github.com/ocaml/ocaml/pull/14571).
- *Paper §4.4.3, static split of the remembered sets; fast path for a single domain:* both kept. The split rotates the starting table per domain. Global roots, which the paper does not discuss, are scanned by the first participant only. The single-domain test is made once per collection, and the end barrier is skipped with one participant.
- *Not in the paper:* the split end barrier and the post-barrier bookkeeping (custom blocks [#12439](https://github.com/ocaml/ocaml/pull/12439), `Gc.finalise_last` [#12001](https://github.com/ocaml/ocaml/pull/12001), memprof [#14057](https://github.com/ocaml/ocaml/pull/14057)); ephemeron key locking ([#13643](https://github.com/ocaml/ocaml/pull/13643)), where previously ephemeron-reachable young values were promoted unconditionally; the start of marking inside a minor collection ([#13580](https://github.com/ocaml/ocaml/pull/13580)); the major slice scheduled at half arena rather than inside the minor collection ([#11750](https://github.com/ocaml/ocaml/pull/11750)); one-word Forward short-circuiting only ([#14571](https://github.com/ocaml/ocaml/pull/14571)).
- *Paper §6, GC statistics:* the paper noted that the stop-the-world collector performs more minor collections, because whenever one domain's arena fills up, all domains must collect. This is still the case: the arenas are separate committed segments of one reservation, and a full arena triggers a global collection.

## Open questions

- The release ordering in the promotion protocol publishes the forwarding pointer and the closure prefix. The remaining fields of a copy are written later by the winner. No comment states the invariant that no other domain reads those fields before the end barrier. Our reading is that this holds because copies made during marking are already `MARKED` and so are not traced, and that no marking happens during a collection that runs before marking starts. We have not checked every path, for example ephemeron marking.
- [`caml_final_update_last_minor`](sym:caml_final_update_last_minor) tests [`Promoted_hd`](sym:Promoted_hd) on the young `Gc.finalise_last` values registered by this domain, after the end barrier. Nothing we found prevents a domain from registering such a finaliser for a block in *another* domain's arena, which would break invariant 4 above.
- [`caml_domain_terminate`](sym:caml_domain_terminate) does not check that the arena is empty when it frees it. It relies on nothing allocating in the minor heap between the last collection in its loop and [`stop_active_domain`](sym:stop_active_domain).

## Notes in the source

- Note [Minor GC overview] (runtime/minor_gc.c) — the STW parallel collector, root order, remembered-set sharing, the end barrier and post-barrier work.
- Note [Promotion protocol] (runtime/minor_gc.c) — the `In_progress_hd` CAS, forwarding pointer, release/acquire ordering, losers, single-domain fast path, colour of copies.
- Note [Pointers between minor heaps] (runtime/minor_gc.c) — why a domain may point into another's arena, and the invariants that make it sound.
- Note [minor heap layout] (runtime/domain.c) — reservation, per-domain reservation and arena.
- Note [Allocation triggers and young_limit] (runtime/caml/domain_state.tbl) — how a domain enters the runtime to collect.
- Note [Write barrier] (runtime/memory.c) — how remembered-set entries are created.
- Note [Ephemerons at minor GC] (runtime/weak.c) — data promotion and key locking.
- Note [Finalisers and GC phases] — `Gc.finalise` and `Gc.finalise_last` across minor and major collections.
- Note [Memprof tracked blocks are weak] — why tracked blocks are not roots.
- Note [Major GC phases and mark delay] (runtime/caml/major_gc.h) — why marking starts inside a minor collection.
- Note [Stop-the-world sections] and Note [Domain termination] (runtime/domain.c) — the STW mechanism and the termination protocol.
- Note [Generational stack scanning] (runtime/caml/stack.h) — why a minor collection may stop scanning a stack early.
