# 12. Observing, tuning and debugging the GC

The runtime exposes the collector through four channels. **GC parameters**
are read from the environment at start-up and can be changed by a running
program through the `Gc` module. **Statistics** summarise allocation and
heap size for the whole program. **Runtime events** are a low-overhead trace of
what each domain's collector is doing, written to shared memory and read by an
external tool. Finally, the **debug runtime** adds assertions, memory poisoning
and heap verification for runtime developers. One idea recurs in all four:
domains do not synchronise to keep these views exact. Parameters are atomics read
without a stop-the-world (STW) section, statistics are copied between domains
only at STW boundaries, and each domain writes events to its own ring.

**Source files:** [`runtime/gc_ctrl.c`](src:runtime/gc_ctrl.c),
[`runtime/gc_stats.c`](src:runtime/gc_stats.c),
[`runtime/caml/gc_stats.h`](src:runtime/caml/gc_stats.h),
[`runtime/startup_aux.c`](src:runtime/startup_aux.c),
[`runtime/caml/config.h`](src:runtime/caml/config.h),
[`runtime/runtime_events.c`](src:runtime/runtime_events.c),
[`runtime/caml/runtime_events.h`](src:runtime/caml/runtime_events.h),
[`otherlibs/runtime_events/runtime_events.mli`](src:otherlibs/runtime_events/runtime_events.mli),
[`stdlib/gc.mli`](src:stdlib/gc.mli),
[`runtime/caml/misc.h`](src:runtime/caml/misc.h),
[`runtime/HACKING.adoc`](src:runtime/HACKING.adoc),
[`tools/ocaml.py`](src:tools/ocaml.py).

## GC parameters

### Where parameters come from

At start-up [`caml_parse_ocamlrunparam`](sym:caml_parse_ocamlrunparam) reads
the environment variable `OCAMLRUNPARAM` (or `CAMLRUNPARAM` if the first is
unset) into a static `struct caml_params`, exported read-only as
[`caml_params`](src:runtime/startup_aux.c#text=const struct caml_params* const caml_params = &params;). The string is a comma-separated list of
items, each a letter followed by `=value`.
[`caml_parse_startup_params`](sym:caml_parse_startup_params) dispatches on the
letter and calls [`scanmult`](sym:scanmult), which accepts decimal or `0x`
hexadecimal and an optional `k`, `M` or `G` multiplier (powers of 1024).
Unknown letters are skipped silently. The defaults are filled in first by
[`caml_init_startup_params`](sym:caml_init_startup_params), from constants in
[`runtime/caml/config.h`](src:runtime/caml/config.h) and
[`runtime/caml/domain.h`](src:runtime/caml/domain.h).

[`caml_init_gc`](sym:caml_init_gc) then copies the parameters into the
variables the collector actually reads. Most of these are process-wide
`_Atomic uintnat` globals: [`caml_percent_free`](sym:caml_percent_free),
[`caml_custom_major_ratio`](sym:caml_custom_major_ratio) and friends, and
[`caml_max_stack_wsize`](sym:caml_max_stack_wsize). The minor heap size
is the exception: it is a field of `Caml_state`, so each domain has its own.
Start-up-only parameters (`d`, `e`, `V`, `c`) stay in
`caml_params` and cannot be changed later.

`Sys.runtime_parameters ()` returns the current values in `OCAMLRUNPARAM`
syntax ([`caml_runtime_parameters`](sym:caml_runtime_parameters)), including any
non-default GC tweaks. Its `s=` item is the *calling* domain's minor heap size.

### The parameter table

| Letter | `Gc.control` field | Default | Stored in | Scope | Notes |
|---|---|---|---|---|---|
| `s` | `minor_heap_size` | [`Minor_heap_def`](sym:Minor_heap_def) = 262144 words | `Caml_state->minor_heap_wsz` | per domain | Rounded up to whole pages and to at least [`Minor_heap_min`](sym:Minor_heap_min) words by [`caml_norm_minor_heap_size`](sym:caml_norm_minor_heap_size). |
| `o` | `space_overhead` | [`Percent_free_def`](sym:Percent_free_def) = 120 | `caml_percent_free` | global | The main pacing input (see [Chapter 8](08-major-gc.md)). Values below 1 become 1. |
| `M` | `custom_major_ratio` | [`Custom_major_ratio_def`](sym:Custom_major_ratio_def) = 44 | `caml_custom_major_ratio` | global | Percentage of the major heap; scales the pacing credit of out-of-heap memory held by custom blocks. |
| `m` | `custom_minor_ratio` | [`Custom_minor_ratio_def`](sym:Custom_minor_ratio_def) = 100 | `caml_custom_minor_ratio` | global | Percentage of the minor heap; out-of-heap memory held by young custom blocks above this forces a minor GC. |
| `n` | `custom_minor_max_size` | [`Custom_minor_max_bsz_def`](sym:Custom_minor_max_bsz_def) = 70000 bytes | `caml_custom_minor_max_bsz` | global | Custom blocks holding more than this are allocated directly in the major heap. |
| `l` | `stack_limit` | [`Max_stack_def`](sym:Max_stack_def) = 128M words | `caml_max_stack_wsize` | global | Maximum size of any fiber stack. |
| `v` | `verbose` | 0 (debug runtime: `0x3f`) | [`caml_verb_gc`](sym:caml_verb_gc) | global | Bit set of message classes; see [GC messages](#gc-messages-the-v-flags). |
| `d` | none | [`Max_domains_def`](sym:Max_domains_def) = 128 on 64-bit, 16 on 32-bit | `caml_params->max_domains` | start-up only | Must be between 1 and [`Max_domains_max`](sym:Max_domains_max) = 4096 ([`caml_validate_startup_params`](sym:caml_validate_startup_params)). Sizes the minor-heap reservation, the statistics array and the runtime-events file. |
| `e` | none | [`Default_runtime_events_log_wsize`](sym:Default_runtime_events_log_wsize) = 16 | `caml_params->runtime_events_log_wsize` | start-up only | Each domain's event ring holds 2^e words. |
| `V` | none | 0 | `caml_params->verify_heap` | start-up only | Heap verification; see [below](#heap-verification). |
| `c` | none | 0 | `caml_params->cleanup_on_exit` | start-up only | Shut the runtime down and free its memory at exit ([#12964](https://github.com/ocaml/ocaml/pull/12964)). |
| `X`*name* | `Gc.Tweak` | per tweak | the tweak's own global | global | See [GC tweaks](#gc-tweaks). |

The remaining letters are not about memory management: `b` (backtraces), `p`
(parser trace), `R` (hash-table randomisation), `S` (system stack size of new
threads, default [`Sys_stack_def`](sym:Sys_stack_def) = 0, meaning the system
default), `t` (trace level, debug runtime only) and `W` (runtime warnings).

Four `Gc.control` fields describe the OCaml 4 free-list allocator and have no
meaning in OCaml 5: `major_heap_increment`, `max_overhead`,
`allocation_policy` and `window_size`. [`caml_gc_get`](sym:caml_gc_get)
leaves them as 0 and [`caml_gc_set`](sym:caml_gc_set) never reads them
([#13440](https://github.com/ocaml/ocaml/pull/13440) documented this). In
particular there is no automatic compaction, so no `max_overhead` trigger: the
heap is compacted only by `Gc.compact` (see [Chapter 11](11-compaction.md)).
Some OCaml 4 constants survive unused in `config.h`:
[`Heap_chunk_min`](sym:Heap_chunk_min),
[`Major_window_def`](sym:Major_window_def),
[`Max_major_window`](sym:Max_major_window) and
[`Allocation_policy_def`](sym:Allocation_policy_def).

### Changing parameters at run time

[`caml_gc_set`](sym:caml_gc_set) applies a `Gc.control` record in a fixed
order:

1. `stack_limit`, through
   [`caml_change_max_stack_size`](sym:caml_change_max_stack_size). The new
   limit is raised if necessary to cover the stack the *calling* fiber is
   already using. Other fibers and other domains are not checked.
2. `space_overhead`, `verbose` and the three custom-block parameters, each a
   relaxed atomic store (the last three only if the record has at least 11
   fields, for compatibility with records built before 4.08).
3. `minor_heap_size` last, because changing it empties the minor heap, which
   invalidates the record argument and can raise `Out_of_memory`.

The global parameters need no STW section because every reader loads them
again each time it uses them; a new `space_overhead` takes effect at each
domain's next pacing computation. Making these variables atomic removed C data
races without changing that design
([#13691](https://github.com/ocaml/ocaml/pull/13691),
[#13895](https://github.com/ocaml/ocaml/pull/13895)). The OCaml side marks
`Gc.get` and `Gc.set` with the alert `unsynchronized_access`: two domains
doing read-modify-write on the parameters can lose each other's updates.

The minor heap size is per domain. All minor heaps live in one virtual-memory
reservation sized for `max_domains` heaps of
[`caml_minor_heap_max_wsz`](sym:caml_minor_heap_max_wsz) words each (see
Note [minor heap layout] and [Chapter 3](03-domains.md)). If the new size is
larger than that maximum, [`caml_update_minor_heap_max`](sym:caml_update_minor_heap_max)
runs an STW section, [`stw_resize_minor_heaps_reservation`](sym:stw_resize_minor_heaps_reservation),
in which every domain empties its minor heap, the reservation is remapped,
and each domain re-commits an arena of its *previous* size. Then
[`caml_set_minor_heap_size`](sym:caml_set_minor_heap_size) resizes only the
calling domain's arena. Consequences:

- `Gc.get ()` returns the calling domain's minor heap size, not a
  program-wide value.
- A domain spawned later starts with the `OCAMLRUNPARAM` value
  (`caml_params->init_minor_heap_wsz`), not its parent's current size
  ([`domain_thread_func`](sym:domain_thread_func)).
- When the reservation grows, the calling domain reallocates its own arena
  twice; a FIXME in `caml_gc_set` records this.

### GC tweaks

A **GC tweak** is a named, unstable integer parameter meant for GC developers
([#14367](https://github.com/ocaml/ocaml/pull/14367), OCaml 5.5). The table
[`gc_tweaks`](sym:gc_tweaks) maps each name to an `atomic_uintnat`:

| Tweak | Default | Used by |
|---|---|---|
| `mark_stack_prune_factor` | 32 ([`caml_mark_stack_prune_factor`](sym:caml_mark_stack_prune_factor)) | Bounds the mark stack to 1/factor of the domain's major heap before it is pruned (see [Chapter 8](08-major-gc.md)). |
| `small_heap_limit` | [`Small_heap_limit_def`](sym:Small_heap_limit_def) = 262144 ([`caml_small_heap_limit`](sym:caml_small_heap_limit)) | Minimum work, counted from the start of the cycle, before marking may start (the Idle sub-state of [Chapter 8](08-major-gc.md#mark-delay-and-the-idle-sub-state)), so that small heaps are not collected continuously. |
| `cache_stacks_per_class` | 128, or 1 when stacks are mapped with `MAP_STACK` ([`caml_cache_stacks_per_class`](sym:caml_cache_stacks_per_class)) | Number of free fiber stacks kept per size class (see [Chapter 10](10-fibers.md)). |

`OCAMLRUNPARAM=Xname=value` sets a tweak at start-up and `OCAMLRUNPARAM=Xhelp`
lists the tweaks with their initial values; an unknown name prints a warning
and is ignored. At run time `Gc.Tweak.set` and `Gc.Tweak.get` look the name up
with [`caml_lookup_gc_tweak`](sym:caml_lookup_gc_tweak) and raise
`Invalid_argument` for an unknown name. Values are not validated.
`Gc.Tweak.list_active` returns the tweaks whose value differs from the value
recorded by [`caml_init_gc_tweaks`](sym:caml_init_gc_tweaks), which runs
*before* `OCAMLRUNPARAM` is parsed, so a tweak set in the environment counts as
active. The same list is appended to `Sys.runtime_parameters ()`.

### Ramp-up phases

The major GC's pacing assumes a steady state: every word allocated in the
major heap is matched by a word becoming garbage, so allocation is turned into
collection work (see Note [Major GC pacing]). While live data is growing this
makes the GC work for nothing. A **ramp-up phase** tells the GC to stop
charging allocation as collection work
([#13300](https://github.com/ocaml/ocaml/pull/13300), OCaml 5.4).

`Gc.ramp_up f` ([`caml_gc_ramp_up`](sym:caml_gc_ramp_up)) sets the
`CAML_GC_RAMP_UP` bit in the calling domain's `Caml_state->gc_policy`, so the
phase is per domain. While the bit is set,
[`caml_update_major_allocated_words`](sym:caml_update_major_allocated_words)
adds each major allocation to `allocated_words_suspended` as well as to
`allocated_words`, and the pacing computation in
[`update_major_slice_work`](sym:update_major_slice_work) charges

    allocated_words - allocated_words_suspended + allocated_words_resumed

instead of `allocated_words`. `Gc.ramp_up` returns the number of words it
suspended. Passing that number to `Gc.ramp_down`
([`caml_gc_ramp_down`](sym:caml_gc_ramp_down)) adds it to
`allocated_words_resumed`, so the postponed work is charged at the next slice.
Phases nest: the `current_ramp_up_allocated_words_diff` field of
`Caml_state` lets an inner phase report only its own suspended words (the
comment on the field in
[`runtime/caml/domain_state.tbl`](src:runtime/caml/domain_state.tbl) explains
the bookkeeping). If `f` raises, [`caml_ml_gc_ramp_up`](sym:caml_ml_gc_ramp_up)
resumes the suspended work before re-raising.

Only the allocation term of pacing is suspended. Work driven by custom blocks
(`caml_alloc_dependent_memory`, `caml_adjust_gc_speed`) is still charged. Which
allocations count is also narrower than it looks; see
[Open questions](#open-questions).

## Statistics

### Live, sampled and orphaned statistics

Each domain counts its own allocation in `Caml_state` fields
(`stat_minor_words`, `stat_promoted_words`, `stat_major_words`,
`stat_forced_major_collections`) and its own heap usage in the
[`heap_stats`](sym:runtime/caml/gc_stats.h:heap_stats) of its shared-heap state
(see [Chapter 7](07-major-heap.md)). No other domain reads these while the
owner runs; they are the **live statistics**. The design comment in
[`runtime/caml/gc_stats.h`](src:runtime/caml/gc_stats.h) introduces two more
copies:

- **Sampled statistics** are a snapshot of one domain's live statistics,
  kept in the array [`sampled_gc_stats`](sym:sampled_gc_stats), indexed by
  domain index. [`caml_collect_gc_stats_sample_stw`](sym:caml_collect_gc_stats_sample_stw)
  refreshes a domain's entry inside STW sections only: at the end of every
  minor collection (in [`caml_empty_minor_heap_promote`](sym:caml_empty_minor_heap_promote))
  and when a major cycle ends, after any compaction (in
  [`stw_try_cycle_all_domains`](sym:stw_try_cycle_all_domains),
  [#12850](https://github.com/ocaml/ocaml/pull/12850)).
- **Orphaned statistics** belong to domains that have terminated. Heap
  statistics move to the global pool list with the domain's pools, in
  [`caml_orphan_shared_heap`](sym:caml_orphan_shared_heap). Allocation
  statistics move to `orphaned_alloc_stats` under a mutex, in
  [`caml_orphan_alloc_stats`](sym:caml_orphan_alloc_stats)
  ([#15092](https://github.com/ocaml/ocaml/pull/15092) fixed their loss).

A terminating domain must not be counted twice: once in its sample and once in
the orphans. So while `terminating` is set, `caml_collect_gc_stats_sample_stw`
*clears* the domain's sample instead of refreshing it
([#12597](https://github.com/ocaml/ocaml/pull/12597)). Orphaning at that point
would be too early, because the domain can still allocate (for example, while
running finalisers) before it leaves the STW set. The cleared sample also lets a
later domain that reuses the index start from zero.

### What the `Gc` functions return

[`caml_compute_gc_stats`](sym:caml_compute_gc_stats) builds the program-wide
view. It sums, in order:

1. the orphaned heap and allocation statistics;
2. for every other domain index, the sampled allocation and heap statistics;
3. for the calling domain, its *live* allocation statistics but its *sampled*
   heap statistics (a FIXME asks whether the live ones should be used).

| Function | Implementation | What it sees |
|---|---|---|
| `Gc.quick_stat` | [`caml_gc_quick_stat`](sym:caml_gc_quick_stat) | `caml_compute_gc_stats`, plus the global counters [`caml_major_cycles_completed`](sym:caml_major_cycles_completed), [`caml_minor_collections_count`](sym:caml_minor_collections_count), [`caml_compactions_count`](sym:caml_compactions_count). Other domains as of their last minor GC or cycle end. |
| `Gc.stat` | [`caml_gc_stat`](sym:caml_gc_stat) | Runs a full major GC (three cycles, see Note [Why Gc.full_major runs three cycles]) and then `quick_stat`. Deprecated in favour of writing those two calls ([#12023](https://github.com/ocaml/ocaml/pull/12023)). |
| `Gc.counters` | [`caml_gc_counters`](sym:caml_gc_counters) | The calling domain's live counters only, plus words allocated since its last minor GC and since its last major slice. |
| `Gc.minor_words` | [`caml_gc_minor_words_unboxed`](sym:caml_gc_minor_words_unboxed) | The calling domain only, including the current minor heap. |
| `Gc.allocated_bytes` | `Gc.counters` in OCaml | The calling domain only. |

So in a program with several domains, `Gc.counters` and `Gc.quick_stat` do
not agree, and neither is exact. Even with one domain they differ:
`quick_stat`'s `minor_words` and `major_words` are the `stat_*` fields,
which are updated only at a minor GC and at a major slice respectively, while
`counters` adds the words allocated since. The only consistent program-wide
snapshot is `Gc.full_major ()` followed at once by `Gc.quick_stat ()`, which is
what `Gc.stat` does.

Two further approximations:

- Maxima cannot be summed, but `caml_compute_gc_stats` sums per-domain
  `pool_max_words` and `large_max_words`; its comment calls this "completely
  wrong". `top_heap_words` is therefore an upper bound on the true peak.
- When a domain terminates there is a short window, after it has left the STW
  set and before `caml_orphan_alloc_stats` in
  [`caml_domain_terminate`](sym:caml_domain_terminate), in which its
  allocation statistics are in neither its (cleared) sample nor the orphans.
  A concurrent `quick_stat` can see the totals drop and then recover.

### The fields of `Gc.stat` in OCaml 5

The heap fields are computed from `struct heap_stats` (see
[Chapter 7](07-major-heap.md) for pools and large allocations):

| Field | OCaml 5 value | Meaning now |
|---|---|---|
| `minor_words`, `promoted_words`, `major_words` | summed alloc stats | As in 4.x. `major_words` includes promoted words. |
| `minor_collections` | `caml_minor_collections_count` | Number of STW minor collections (all domains together). |
| `major_collections` | `caml_major_cycles_completed` | Completed major cycles. |
| `heap_words` | `pool_words + large_words` | All memory held in pools plus large allocations (large includes their allocator header). |
| `heap_chunks` | 0 | No longer meaningful. |
| `live_words` | `pool_live_words + large_words` | Words in allocated slots, *including garbage not yet swept*. Not "reachable" words. |
| `live_blocks` | `pool_live_blocks + large_blocks` | Same caveat. |
| `free_words` | `pool_words - pool_live_words - pool_frag_words` | Free slots in pools. Large allocations contribute nothing: freed ones go back to `malloc`. |
| `free_blocks`, `largest_free` | 0 | No free list to measure. |
| `fragments` | `pool_frag_words` | Per-slot slack (a block smaller than its size class) plus pool headers and padding. `gc.mli` still gives the 4.x meaning ("1-words free blocks"). |
| `compactions` | `caml_compactions_count` | |
| `top_heap_words` | `pool_max_words + large_max_words` | Upper bound; see above. |
| `stack_size` | [`caml_current_stack_size`](sym:caml_current_stack_size) | Words used by the calling fiber's stack only (restored in 5.5). |
| `forced_major_collections` | summed alloc stats | Calls to `Gc.full_major`, `Gc.compact` and `Gc.stat`. |
| `live_stacks_words` | [`caml_live_stacks_memory`](sym:caml_live_stacks_memory) | All fiber stacks of all domains, including cached free stacks (since 5.5). |

`live_words` counts garbage because heap statistics are updated by allocation
and by sweeping, not by marking: an unreachable block stays "live" until the
sweeper frees its slot, up to one cycle after it became unreachable.

## Runtime events

### The transport

**Runtime events** ([#10964](https://github.com/ocaml/ocaml/pull/10964), OCaml
5.0) are a tracing system that is always compiled in; when disabled, each probe
costs a function call and a test of a flag. When enabled, the runtime creates a file
`<pid>.events` (in the current directory, or in `OCAML_RUNTIME_EVENTS_DIR`)
and maps it. The layout comment in
[`runtime/runtime_events.c`](src:runtime/runtime_events.c) describes it: a
header; one **ring** per domain index, `max_domains` of them, each 2^e
64-bit words (512 KiB by default); and a table of names of user-defined event
types. Each domain writes only its own ring
([`write_to_ring`](sym:write_to_ring) indexes it by `Caml_state->id`), so
writers never synchronise with each other. The ring is a flight recorder: when
a write would overwrite unread data, the writer advances the ring's head past
the oldest events instead of waiting. A message is a header word (length,
runtime or user, message type, event id), a timestamp from
[`caml_time_counter`](sym:caml_time_counter), and an optional payload.
Readers poll the head and tail indices and detect, after the fact, that the
writer overtook them; they then drop those events and report how many words
were lost. A domain index can be reused after a domain terminates, so one ring
can hold events of successive domains, separated by `EV_DOMAIN_SPAWN` and
`EV_DOMAIN_TERMINATE` lifecycle events.

The runtime emits four kinds of message:

- **spans**: an `EV_BEGIN` and a matching `EV_EXIT` for a value of
  [`ev_runtime_phase`](sym:ev_runtime_phase), written by
  [`caml_ev_begin`](sym:caml_ev_begin) and [`caml_ev_end`](sym:caml_ev_end);
- **counters**: a value of [`ev_runtime_counter`](sym:ev_runtime_counter) with a
  64-bit payload ([`caml_ev_counter`](sym:caml_ev_counter));
- **lifecycle** events: ring start, stop, pause and resume, domain spawn and
  terminate, fork, process creation ([`caml_ev_lifecycle`](sym:caml_ev_lifecycle));
- **allocation histograms** (`EV_ALLOC`), only in the instrumented runtime; see
  [below](#runtime-variants).

### GC spans

Spans nest. The "Where" column names the function that emits the span.

| Span | Where | What it covers |
|---|---|---|
| `EV_MINOR` | [`caml_empty_minor_heap_promote`](sym:caml_empty_minor_heap_promote) | This domain's part of a minor collection (promotion), see [Chapter 6](06-minor-gc.md). |
| `EV_MINOR_GLOBAL_ROOTS` | same | Promoting from global roots. |
| `EV_MINOR_REMEMBERED_SET` | same | Remembered set; contains `EV_MINOR_FINALIZERS_OLDIFY`, `EV_MINOR_MEMPROF_ROOTS` and `EV_MINOR_REMEMBERED_SET_PROMOTE`. |
| `EV_MINOR_LOCAL_ROOTS` | same | Local roots (stacks, local root lists); contains `EV_MINOR_LOCAL_ROOTS_PROMOTE`. |
| `EV_MINOR_LEAVE_BARRIER` | same | Waiting for other domains at the end of the minor GC (only with more than one participant); the wait does opportunistic major work. |
| `EV_MINOR_EPHE_CLEAN`, `EV_MINOR_MEMPROF_CLEAN`, `EV_MINOR_FINALIZED`, `EV_MINOR_FINALIZERS_ADMIN`, `EV_MINOR_CLEAR` | [`caml_stw_empty_minor_heap_no_major_slice`](sym:caml_stw_empty_minor_heap_no_major_slice) | Post-promotion clean-up of ephemerons, memprof, finalisers, and resetting the minor heap. |
| `EV_EMPTY_MINOR` | [`caml_empty_minor_heaps_once`](sym:caml_empty_minor_heaps_once) | A requested minor GC, including the time to get the STW section. |
| `EV_MAJOR` | [`caml_poll_gc_work`](sym:caml_poll_gc_work) | A major slice run because this domain was asked for one. |
| `EV_MAJOR_SLICE` | [`major_collection_slice`](sym:major_collection_slice) | One slice; contains `EV_MAJOR_SWEEP`, `EV_MAJOR_MARK`, `EV_MAJOR_EPHE_MARK`, `EV_MAJOR_EPHE_SWEEP`. Opportunistic slices emit it only if `v` has `0x40`. |
| `EV_MAJOR_MARK_OPPORTUNISTIC` | [`caml_do_opportunistic_major_slice`](src:runtime/minor_gc.c#text=(caml_domain_state* domain_state, void* unused)) (only if `v` has `0x40`), [`caml_mark_roots_stw`](sym:caml_mark_roots_stw) | Major work done while waiting in an STW section. |
| `EV_MAJOR_MARK_ROOTS`, `EV_MAJOR_MEMPROF_ROOTS` | [`caml_mark_roots_stw`](sym:caml_mark_roots_stw) | Marking roots when marking starts (see Note [Roots at the start of marking]). |
| `EV_MAJOR_GC_PHASE_CHANGE` | [`stw_try_complete_gc_phase`](sym:stw_try_complete_gc_phase) | The STW section that moves to the next major phase. |
| `EV_MAJOR_GC_CYCLE_DOMAINS` | [`stw_try_cycle_all_domains`](sym:stw_try_cycle_all_domains) | The STW section that ends a major cycle; contains `EV_MAJOR_MEMPROF_CLEAN` and `EV_MAJOR_GC_STW` (colour rotation, verification, compaction, statistics). See Note [Ending a major cycle]. |
| `EV_MAJOR_FINISH_CYCLE` | [`stw_finish_major_cycle`](sym:stw_finish_major_cycle) | A forced end of cycle (`Gc.major`, `Gc.full_major`, ...). |
| `EV_MAJOR_FINISH_MARKING`, `EV_MAJOR_FINISH_SWEEPING` | [`caml_finish_marking`](sym:caml_finish_marking), [`caml_finish_sweeping`](sym:caml_finish_sweeping) | Running marking or sweeping to completion on this domain. |
| `EV_COMPACT` | [`caml_compact_heap`](sym:caml_compact_heap) | Compaction; contains `EV_COMPACT_EVACUATE`, `EV_COMPACT_FORWARD`, `EV_COMPACT_RELEASE`. See [Chapter 11](11-compaction.md). |
| `EV_FINALISE_UPDATE_FIRST`, `EV_FINALISE_UPDATE_LAST` | [`caml_final_update_first`](sym:caml_final_update_first), [`caml_final_update_last`](sym:caml_final_update_last) | Finding finalisable values (see [Chapter 9](09-weak-final-lazy.md)). |
| `EV_STW_LEADER` | [`caml_try_run_on_all_domains_with_spin_work`](sym:caml_try_run_on_all_domains_with_spin_work) | The domain that started an STW section, from winning leadership until its own callback returns. |
| `EV_STW_HANDLER` | [`stw_handler`](sym:stw_handler) | Another domain taking part in an STW section. |
| `EV_STW_API_BARRIER` | [`stw_api_barrier`](sym:stw_api_barrier) | Waiting at the barrier at the start of an STW section: time-to-safepoint of the slowest domain. |
| `EV_INTERRUPT_REMOTE` | [`caml_handle_gc_interrupt`](sym:caml_handle_gc_interrupt) | Handling interrupts queued by other domains. |
| `EV_DOMAIN_RESIZE_HEAP_RESERVATION` | [`domain_resize_heaps_reservation_from_stw_single`](sym:domain_resize_heaps_reservation_from_stw_single) | Remapping the minor-heap reservation. |
| `EV_DOMAIN_CONDITION_WAIT` | [`caml_ml_condition_wait`](sym:caml_ml_condition_wait) | Blocked in `Condition.wait` (useful to explain gaps). |
| `EV_EXPLICIT_GC_SET`, `_STAT`, `_MINOR`, `_MAJOR`, `_FULL_MAJOR`, `_MAJOR_SLICE`, `_COMPACT`, `_RAMP_UP` | [`caml_gc_set`](sym:caml_gc_set), [`caml_gc_stat`](sym:caml_gc_stat), [`caml_gc_minor`](sym:caml_gc_minor), [`gc_major_res`](sym:gc_major_res), [`gc_full_major_res`](sym:gc_full_major_res), [`caml_gc_major_slice`](sym:caml_gc_major_slice), [`caml_gc_compaction`](sym:caml_gc_compaction), [`caml_gc_ramp_up`](sym:caml_gc_ramp_up) | The corresponding `Gc` function. |

Because the stream is per domain, STW behaviour is read by lining up rings:
the `EV_STW_API_BARRIER` spans of the domains that arrived early show how
long they waited for the last one. A backup thread acting for a domain in a
blocking section (Note [Backup threads]) writes to that domain's ring.

### GC counters

| Counter | Where | Value |
|---|---|---|
| `EV_C_FORCE_MINOR_ALLOC_SMALL` | [`caml_alloc_small_dispatch`](sym:caml_alloc_small_dispatch) | 1 when an allocation found the minor heap full. |
| `EV_C_FORCE_MINOR_MAKE_VECT` | [`caml_uniform_array_make`](sym:caml_uniform_array_make) | 1 when `Array.make` forced a minor GC. |
| `EV_C_FORCE_MINOR_SET_MINOR_HEAP_SIZE` | [`caml_set_minor_heap_size`](sym:caml_set_minor_heap_size) | 1 per resize. |
| `EV_C_FORCE_MINOR_MEMPROF` | [`caml_memprof_sample_young`](sym:caml_memprof_sample_young) | 1 when memprof forced a minor GC. |
| `EV_C_MINOR_PROMOTED`, `EV_C_MINOR_PROMOTED_WORDS` | [`caml_empty_minor_heap_promote`](sym:caml_empty_minor_heap_promote) | Bytes and words this domain promoted ([#14189](https://github.com/ocaml/ocaml/pull/14189) added the word versions). |
| `EV_C_MINOR_ALLOCATED`, `EV_C_MINOR_ALLOCATED_WORDS` | [`caml_ev_minor_allocated`](sym:caml_ev_minor_allocated) | Bytes and words allocated in this domain's minor heap since its previous minor GC; also emitted once at exit by [`caml_do_exit`](sym:caml_do_exit) for the unflushed remainder. |
| `EV_C_REQUEST_MAJOR_ALLOC_SHR` | [`alloc_shr`](sym:alloc_shr) | 1 when direct major allocation since the last slice exceeded a fifth of the minor heap and requested a slice. |
| `EV_C_REQUEST_MAJOR_ADJUST_GC_SPEED` | [`caml_adjust_gc_speed`](sym:caml_adjust_gc_speed) | 1 when out-of-heap resources requested a slice. |
| `EV_C_REQUEST_MINOR_REALLOC_REF_TABLE`, `_EPHE_REF_TABLE`, `_CUSTOM_TABLE` | [`realloc_generic_table`](sym:realloc_generic_table) | 1 when a remembered-set table reached its threshold and requested a minor GC. |
| `EV_C_MAJOR_HEAP_POOL_WORDS`, `_POOL_LIVE_WORDS`, `_LARGE_WORDS`, `_POOL_FRAG_WORDS`, `_POOL_LIVE_BLOCKS`, `_LARGE_BLOCKS` | [`stw_try_cycle_all_domains`](sym:stw_try_cycle_all_domains) | This domain's heap statistics at the end of each cycle ([#11919](https://github.com/ocaml/ocaml/pull/11919)). |
| `EV_C_MAJOR_HEAP_WORDS`, `EV_C_MAJOR_ALLOCATED_WORDS`, `EV_C_MAJOR_DIRECT_ALLOCATED_WORDS`, `EV_C_MAJOR_SUSPENDED_ALLOCATED_WORDS`, `EV_C_MAJOR_RESUMED_ALLOCATED_WORDS` | [`update_major_slice_work`](sym:update_major_slice_work) | Pacing inputs for this slice ([#15001](https://github.com/ocaml/ocaml/pull/15001) added the last three). |
| `EV_C_MAJOR_ALLOCATED_WORK`, `EV_C_MAJOR_DEPENDENT_WORK`, `EV_C_MAJOR_EXTRA_WORK`, `EV_C_MAJOR_WORK_COUNTER`, `EV_C_MAJOR_ALLOC_COUNTER`, `EV_C_MAJOR_SLICE_TARGET`, `EV_C_MAJOR_SLICE_BUDGET` | same | Pacing outputs: work owed by each source, the two global counters, and this slice's target and budget ([#13364](https://github.com/ocaml/ocaml/pull/13364)). |
| `EV_C_MAJOR_SLICE_SWEEP_WORK`, `_MARK_WORK`, `_EPHE_MARK_WORK`, `_EPHE_SWEEP_WORK` | [`major_collection_slice`](sym:major_collection_slice) | Work done in this slice, in words, when non-zero ([#15285](https://github.com/ocaml/ocaml/pull/15285)). |

The pacing and per-slice counters are emitted only when the slice logs events,
so opportunistic slices contribute them only if `v` has `0x40`. That guard
exists because opportunistic slices run in tight loops while a domain waits,
and would otherwise flood the ring. The meaning of each counter is also
documented in [`runtime_events.mli`](src:otherlibs/runtime_events/runtime_events.mli).

### Turning events on and reading them

There are three ways to start tracing:

- set `OCAML_RUNTIME_EVENTS_START` in the environment; then
  [`caml_runtime_events_init`](sym:caml_runtime_events_init) creates the ring
  before any OCaml code runs;
- call `Runtime_events.start ()` from the program;
- call [`caml_runtime_events_start`](sym:caml_runtime_events_start) from C.

Starting and stopping are STW sections, so that no domain is half-way through
a write when the mapping appears or disappears. `Runtime_events.pause` and
`resume` stop and restart writing without unmapping. The ring file is deleted
at exit unless `OCAML_RUNTIME_EVENTS_PRESERVE` is set, which helps with
short-lived programs. If an event does not fit in the ring, the runtime stops
with a fatal error that names the `e` value needed.

A consumer opens a cursor with `Runtime_events.create_cursor`: `None` for the
current process, or `Some (dir, pid)` for another process. It then calls
`Runtime_events.read_poll` with a `Callbacks.t` record holding one function per
message kind (`runtime_begin`, `runtime_end`, `runtime_counter`, `alloc`,
`lifecycle`, `lost_events`, and user events). The C reader in
[`runtime_events_consumer.c`](src:otherlibs/runtime_events/runtime_events_consumer.c)
does the work. The manual chapter
[`manual/src/cmds/runtime-tracing.etex`](src:manual/src/cmds/runtime-tracing.etex)
describes `olly`, from the separate `runtime_events_tools` package:
`olly trace` writes a Chrome/Perfetto trace of the spans, and
`olly latency` reports a histogram of GC pause times.

## Debugging the GC

### Runtime variants

The build produces three variants of the runtime library. `Sys.runtime_variant ()`
([`caml_runtime_variant`](sym:caml_runtime_variant)) reports which one is
linked.

| Variant | Libraries | Built with | Selected by |
|---|---|---|---|
| normal | `libcamlrun`, `libasmrun` | | default |
| **debug runtime** | `libcamlrund`, `libasmrund`, `ocamlrund` | `-DDEBUG` | `-runtime-variant d`, or `runtime/ocamlrund` for bytecode |
| **instrumented runtime** | `libcamlruni`, `libasmruni`, `ocamlruni` | `-DCAML_INSTR` | `-runtime-variant i`; needs `configure --enable-instrumented-runtime` |

The **debug runtime** turns on [`CAMLassert`](sym:CAMLassert), which otherwise
compiles to nothing; a failed assertion calls
[`caml_failed_assert`](sym:caml_failed_assert), which prints the expression,
file and line and aborts. It also prints a banner at start-up and sets
`v=0x3f` by default; `OCAMLRUNPARAM=v=0` silences both. Other debug-only
checks include the no-allocation regions of
[`caml_noalloc_begin`](sym:caml_noalloc_begin) and the poisoning described
below. [`runtime/HACKING.adoc`](src:runtime/HACKING.adoc) gives the commands
for building a test program against the debug runtime in a development tree.

In OCaml 5 the **instrumented runtime** only adds the allocation histograms:
`CAML_EV_ALLOC` in [`caml_shared_try_alloc`](sym:caml_shared_try_alloc) and
in promotion counts major allocations by size into buckets, and one domain
flushes them as an `EV_ALLOC` event at the end of each major cycle
([`caml_ev_alloc_flush`](sym:caml_ev_alloc_flush)). The OCaml 4 instrumented
runtime's other timing probes were replaced by runtime events.

The testsuite runs every test against a variant when `USE_RUNTIME=d` or
`USE_RUNTIME=i` is set (see `testsuite/Makefile`); `ocamltest` then adds the
matching `-runtime-variant` flag.

### Memory poisoning

The debug runtime fills memory that should never be read with recognisable
words, built by [`Debug_tag`](sym:Debug_tag): `0xD700D7D7D700D6D8` on
64-bit, with one byte replaced by a code for the situation:

| Code | Name | Written |
|---|---|---|
| `0x00` | [`Debug_free_minor`](sym:Debug_free_minor) | Over the whole minor heap after each minor GC. |
| `0x01` | [`Debug_free_major`](sym:Debug_free_major) | Into slots freed by the sweeper, into fresh pools, into blocks freed by compaction, and into the fields of a block just allocated by [`caml_shared_try_alloc`](sym:caml_shared_try_alloc). |
| `0x11` | [`Debug_uninit_major`](sym:Debug_uninit_major) | Into the fields of a block allocated by `caml_alloc_shr`, until the caller initialises them. |
| `0x99` | [`Debug_pool_magic`](sym:Debug_pool_magic) | Pool header magic. |

The full list is in [`runtime/caml/misc.h`](src:runtime/caml/misc.h). The
marker asserts that it never marks a poisoned word: in debug builds
[`Is_markable`](sym:Is_markable) checks `v != Debug_free_major`. A crash
on an address like `0xd701d7d7d701d6d8` therefore means "a freed major block
was used". The debugger scripts below decode these values.

### GC messages: the `v` flags

`v` is a bit set. Messages go to standard error through
[`caml_gc_message`](sym:caml_gc_message) (via the macro `CAML_GC_MESSAGE`)
or, for the debugging class, [`caml_gc_log`](sym:caml_gc_log), which prefixes
the domain index (`[03]`). Several classes inherited from OCaml 4 print
nothing in OCaml 5.

| Flag | Constant | What OCaml 5 prints |
|---|---|---|
| `0x001` | `CAML_GC_MSG_MAJOR` | Nothing (no remaining user). |
| `0x002` | `CAML_GC_MSG_MINOR` | Bytes promoted by each minor GC. |
| `0x004` | `CAML_GC_MSG_HEAPSIZE` | Only stack overflows in compare, marshal and unmarshal; the heap growth messages are gone. |
| `0x008` | `CAML_GC_MSG_STACKSIZE` | Remembered-set table growth and bytecode global data growth. |
| `0x010` | `CAML_GC_MSG_COMPACT` | Nothing. |
| `0x020` | `CAML_GC_MSG_PARAMS` | Parameter changes made by `Gc.set`. |
| `0x040` | `CAML_GC_MSG_SLICESIZE` | Pacing inputs and work owed at each slice, catch-up of the work counter, cycle starts, ramp-up entry and exit. Also enables events for opportunistic slices. |
| `0x080` | `CAML_GC_MSG_FINALIZE` | Start and end of running finalisers. |
| `0x100` | `CAML_GC_MSG_STARTUP` | Bytecode executable and shared library search. |
| `0x200` | `CAML_GC_MSG_COMPACT_TRIGGER` | Nothing. |
| `0x400` | `CAML_GC_MSG_STATS` | Program-wide statistics at exit ([`caml_do_exit`](sym:caml_do_exit)). At each cycle end it also computes the previous cycle's measured space overhead, printed only together with `0x800`. |
| `0x800` | `CAML_GC_MSG_DEBUG` | Everything sent to `caml_gc_log`: one line per major slice with its mode, pending interrupts, phase and work done; per-cycle and per-minor-GC summaries; heap verification results. |
| `0x1000` | `CAML_GC_MSG_ADDRSPACE` | `mmap`, commit and `munmap` of heap memory ([`caml_mem_map`](sym:caml_mem_map) and friends). |

For debugging the collector, `v=0x840` (slice sizes plus the debug log) is a
good start. `HACKING.adoc` suggests `v=0xffffffff` for everything. Printing
changes timing, so a race may disappear under heavy logging; runtime events
disturb the program far less.

### Heap verification

`OCAMLRUNPARAM=V=1` enables two checks. Both are made of `CAMLassert`s, so
in the normal runtime they cost time but detect nothing: use them with the
debug runtime.

**Reachability check.** In the STW section that ends a major cycle,
[`stw_try_cycle_all_domains`](sym:stw_try_cycle_all_domains) calls
[`caml_verify_heap_from_stw`](sym:caml_verify_heap_from_stw) on every domain,
after the colours have been rotated and before the domain's pools are cycled
(`caml_cycle_heap`), followed by a barrier. The function walks the heap
depth-first from the domain's roots and from the global roots, using an
address map as the visited set. [`verify_object`](sym:verify_object) asserts
that every reachable block that is not `NOT_MARKABLE` is now `UNMARKED`, that
is, that it was `MARKED` before the rotation (see
Note [Colours and colour rotation]). A reachable block with any other colour
was garbage according to the cycle that just finished, so the sweeper would
free a live object. The walk also asserts that no reachable block is in a
minor heap (the minor heaps are empty at this point) and that infix pointers
lead to closures. It follows continuations through their stacks.

**Sweep check.** Whenever [`caml_sweep`](sym:caml_sweep) finishes its
domain's sweeping with budget left over, [`verify_swept`](sym:verify_swept)
walks every pool and large allocation of the domain. It asserts that the
unswept lists are empty, that every free-list entry is a free slot
([`verify_pool`](sym:verify_pool)), and that no `GARBAGE`-coloured block
remains. It then recomputes allocated, live, free and fragmentation words and
asserts that they equal the domain's incrementally maintained `heap_stats`.
This is the check that keeps the statistics in the previous section honest.

### ThreadSanitizer

There are two ways to run the runtime under ThreadSanitizer (TSan);
`HACKING.adoc` explains the difference.

- Adding `-fsanitize=thread` to `CFLAGS` and `LDFLAGS` instruments only the C
  runtime. This finds data races inside the runtime, such as unsynchronised
  accesses to GC state.
- `configure --enable-tsan` ([#12114](https://github.com/ocaml/ocaml/pull/12114))
  also instruments code generated by `ocamlopt`, so that races in OCaml
  programs are reported. It defines `WITH_THREAD_SANITIZER`, and
  [`runtime/tsan.c`](src:runtime/tsan.c) keeps TSan's shadow call stack
  correct across exceptions and effects.

The collector deliberately races with mutators in some places: for example,
the marker reads fields that `caml_modify` may be writing. Such reads are
hidden from TSan: [`volatile_load_uninstrumented`](sym:volatile_load_uninstrumented)
in the marker is compiled with [`CAMLno_tsan`](sym:CAMLno_tsan), and some hot
functions use `CAMLno_tsan_for_perf`, which an instrumented build can turn
off with `TSAN_INSTRUMENT_ALL`. Tests for the TSan build are in
`testsuite/tests/tsan`.

### Debuggers and post-mortems

[`runtime/HACKING.adoc`](src:runtime/HACKING.adoc) covers getting a backtrace
from a core dump after an assertion failure on Linux (`coredumpctl`) and
points to `rr` for record-and-replay. The tree has debugger extensions
sharing one debugger-neutral core, [`tools/ocaml.py`](src:tools/ocaml.py):

- [`tools/gdb.py`](src:tools/gdb.py) and [`tools/lldb.py`](src:tools/lldb.py)
  print expressions of type `value` as OCaml values (header, tag, colour, and
  the poisoning codes above) and add a command `ocaml find <expr>`;
- `ocaml find` reports where an address lives: which domain's minor heap, or
  which pool list (available, full, unswept available, unswept full) and size
  class, or which large allocation. It walks the same structures as the
  sweeper, so it is a quick way to tell a dangling pointer from a live one.

`tools/gdb-macros` is the older GDB macro set and says it is deprecated.

### Useful tests

Some testsuite directories that exercise the collector:

| Directory | What it covers |
|---|---|
| `testsuite/tests/parallel` | Domains under GC load: spawn and join while collecting (`domain_parallel_spawn_burn*.ml`, including `Gc.set` races), backup threads, `max_domains`, and `domain_terminate_stats.ml` for statistics invariants across termination. |
| `testsuite/tests/weak-ephe-final` | Weak arrays, ephemerons and finalisers, sequential and parallel (`*_par*.ml`). |
| `testsuite/tests/gc-roots` | Global roots, including registration from several domains. |
| `testsuite/tests/compaction` | `Gc.compact`: cycle counts, many domains, the pool free list. |
| `testsuite/tests/misc` | `gctweaks.ml`, `gc_mark_stack_overflow.ml`, `gc_mark_stack_large_entries.ml`, `pool_fragment.ml`, `darkening_work.ml` (write-barrier work is counted), `major_slice_progress.ml`, and classic allocation-heavy benchmarks. |
| `testsuite/tests/lib-runtime-events` | The event transport and its counters, including `test_gc_stats_match.ml` (counters against `Gc` statistics) and `test_instrumented.ml`. |
| `testsuite/tests/gc-rates` | `gcrate.ml` measures mark, sweep, promotion and compaction rates from the event stream. |
| `testsuite/tests/statmemprof` | Memprof sampling across minor and major allocation, promotion and domains. |
| `testsuite/tests/lazy`, `testsuite/tests/effects`, `testsuite/tests/callback` | Lazy values, fibers and C callbacks interacting with minor and major GC. |
| `testsuite/tests/tool-OCAMLRUNPARAM` | Parsing of `OCAMLRUNPARAM`. |

## Changes since the paper

- **Paper:** the evaluation reads its numbers from external measurements; the
  only GC parameter discussed is the space overhead, and the minor heap is
  256K words. **Now:** the minor heap default is unchanged
  ([`Minor_heap_def`](sym:Minor_heap_def)), but the size is per domain and
  resizable at run time; `d`, `e`, `c` and the `X` tweaks are new
  ([#13272](https://github.com/ocaml/ocaml/pull/13272),
  [#11368](https://github.com/ocaml/ocaml/pull/11368),
  [#12964](https://github.com/ocaml/ocaml/pull/12964),
  [#14367](https://github.com/ocaml/ocaml/pull/14367)), and `Gc.ramp_up` lets
  programs override the steady-state pacing assumption
  ([#13300](https://github.com/ocaml/ocaml/pull/13300)).
- **Paper:** no tracing facility. **Now:** runtime events
  ([#10964](https://github.com/ocaml/ocaml/pull/10964)), with user-defined events
  ([#11474](https://github.com/ocaml/ocaml/pull/11474)) and counters added over
  later releases for heap size, pacing and per-slice work.
- **Paper:** not covered. **Now:** statistics are per domain and combined at
  STW boundaries ([#11008](https://github.com/ocaml/ocaml/pull/11008),
  [#11047](https://github.com/ocaml/ocaml/pull/11047)), with later fixes for
  termination ([#12597](https://github.com/ocaml/ocaml/pull/12597),
  [#15092](https://github.com/ocaml/ocaml/pull/15092)) and freshness after
  compaction ([#12850](https://github.com/ocaml/ocaml/pull/12850)).

## Open questions

- Since [#14571](https://github.com/ocaml/ocaml/pull/14571) ("Faster minor
  GC"), promotion adds its words to `allocated_words` in one batch at the end
  of [`caml_empty_minor_heap_promote`](sym:caml_empty_minor_heap_promote),
  bypassing `caml_update_major_allocated_words`. Promoted words are therefore
  never counted as suspended during a ramp-up phase; only direct major
  allocations (`caml_alloc_shr`, unmarshalling) are. Before that change
  promotion went through the same function. Whether this is intended is not
  recorded.
- [`gc_full_major_res`](sym:gc_full_major_res) returns early when a
  finaliser raises, without emitting the end of its
  `EV_EXPLICIT_GC_FULL_MAJOR` span, so a consumer sees an unmatched begin.

## Notes in the source

- Note [Major GC pacing] (major_gc.c): how allocation becomes work; what
  `space_overhead`, `small_heap_limit` and ramp-up feed into.
- Note [Why Gc.full_major runs three cycles] (gc_ctrl.c): why `Gc.stat`,
  `Gc.full_major` and `Gc.compact` loop three times.
- Note [Ending a major cycle] (major_gc.c): the STW section that rotates colours,
  verifies the heap, compacts and samples statistics.
- Note [Colours and colour rotation] (major_gc.c): the invariant that heap
  verification checks.
- Note [minor heap layout] (domain.c): the shared reservation that
  `minor_heap_size` changes resize.
- Note [Stop-the-world sections] (domain.c): what the `EV_STW_*` spans measure.
- Note [Backup threads] (domain.c): why a blocked domain's ring can still
  receive events.
- Note [Domain termination] (domain.c): when a terminating domain's statistics
  are orphaned.
- Note [Pool lists and sweeping] (shared_heap.c): the lists that `verify_swept`
  and `ocaml find` walk.
