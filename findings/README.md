# Findings

Problems in the OCaml runtime found while writing this book, at trunk
commit 32952e4a07 (5.7.0+dev). None of them is fixed on the `notes/*`
branches, which change comments only. Severity is our assessment.

## Confirmed bugs

### 1. `ephe_mark` leaves a dangling young pointer in an ephemeron key

**Severity: memory corruption.** In the release runtime, ephemeron keys
can end up pointing into reused minor-heap memory. In the debug runtime
this trips an assertion.

When the major collector marks an ephemeron, `ephe_mark`
(`runtime/major_gc.c`) short-circuits a key that is a `Forward_tag`
block (a forced lazy value) by storing the forwarded value directly:

```c
Field(ephe, i) = key = f;
```

The forwarded value can be young. Forcing an old lazy value stores a
young result into it through `caml_modify`. Major slices can run while
the minor heap is not empty, both at the half-arena trigger and through
`Gc.major_slice`. `ephe_mark` does not record the key in the domain's
`ephe_ref` remembered set, so the next minor collection moves the
result without updating the key. `caml_ephe_clean` (`runtime/weak.c`)
performs the same short-circuit correctly:

```c
Field(v, i) = child = f;
if (Is_block (f) && Is_young (f))
  add_to_ephe_ref_table(&Caml_state->minor_tables->ephe_ref, v, i);
```

**Reproducer:** [`ephe_forward_key.ml`](ephe_forward_key.ml). Built with
`ocamlfind ocamlopt t.ml` on 5.7.0+dev:

```
short-circuited keys: 2999, corrupted: 692
```

With `-runtime-variant d`:

```
[00] file runtime/major_gc.c; line 578 ### Assertion failed: !Is_young(key) || Ephe_data(ephe) == caml_ephe_none
```

**Likely fix:** record a young `f` as `caml_ephe_clean` does, or do not
short-circuit when `f` is young. The store is also a plain write to a
field that other domains may read concurrently.

### 2. `Gc.ramp_up` no longer suspends promoted words (trunk only)

**Severity: performance regression in unreleased code.**
`caml_update_major_allocated_words` (`runtime/caml/major_gc.h`) adds
allocated words to `allocated_words_suspended` while a ramp-up is in
progress. Before #14571 ("Faster minor GC", commit 1532ddc694),
promotion called it for every promoted block. Now
`caml_empty_minor_heap_promote` adds the whole batch with
`domain->allocated_words += st.allocated_words`, bypassing the function.
During `Gc.ramp_up`, only direct major allocations are therefore
suspended, so the feature has little effect on programs whose heap grows
through promotion. No test covers `ramp_up`.

## Probable bugs (from reading the code; no reproducer yet)

3. **`Gc.finalise_last` on a value in another domain's minor heap.**
   `generic_final_register` (`runtime/finalise.c`) accepts any young
   value. After the minor collection's end barrier,
   `generic_final_minor_update` reads that value's header to see whether
   it was promoted. The owning domain may already have resumed and be
   allocating over that memory, so the finaliser can be run for a live
   value or follow a garbage forwarding pointer. (Chapter 6, "Open
   questions", and Note [Pointers between minor heaps], (I4).)
4. **Leak of orphaned finaliser tables.** After adopting orphaned
   finalisers, `adopt_orphaned_work` (`runtime/major_gc.c`) frees the
   `caml_final_info` structure but not its `first.table` and
   `last.table` arrays.
5. **Unbalanced runtime-event span.** `gc_full_major_res`
   (`runtime/gc_ctrl.c`) returns early when a finaliser raises, before
   `CAML_EV_END(EV_EXPLICIT_GC_FULL_MAJOR)`, so consumers see a begin
   event with no end.
6. **Data race in the instrumented runtime.** `alloc_buckets`
   (`runtime/runtime_events.c`) is a single static array that
   `caml_ev_alloc` increments without synchronisation from every domain.

## Accounting and performance oddities

7. **A continuation's mark work is counted twice.** `do_some_marking`
   charges `Whsize` for a `Cont_tag` block, and `caml_darken_cont` also
   adds it to `mark_work_done_between_slices`. `mark_slice_darken`
   charges `Wosize` for the same case. The work charged for a
   continuation also ignores the depth of its stack.
8. **Skip credit lost.** `caml_darken` discards the credit for skipped
   fields returned by `mark_stack_push_block`.
9. **Sweeping is charged only for surviving slots**, while the pacing
   model assumes that the whole heap is swept. A mostly dead heap is
   therefore swept "for free". This appears to be intended (#14329), but
   the two models disagree.
10. **Adopting a full orphaned pool cannot help an allocation.**
    Orphaned pools are always swept in the current cycle, so when
    `pool_global_adopt` sweeps an adopted full pool it never frees a slot.
    The call still costs a whole-pool statistics pass under the lock and a
    sweep.
11. **Pacing uses the calling domain's heap size** for the dependent
    memory, custom block and catch-up terms, not the total heap size.

## Stale comments and documentation not fixed on the branch

- `stdlib/gc.mli`: `fragments` is described with its OCaml 4 meaning.
  `major_slice` says it does a minor collection, which it does not. The
  `v` flags 0x001, 0x010 and 0x200 print nothing in OCaml 5, and 0x400
  prints only together with 0x800.
- `runtime/caml/config.h`: `Heap_chunk_min`, `Major_window_def`,
  `Max_major_window` and `Allocation_policy_def` are unused.
- `runtime/caml/mlvalues.h`: the requirement that `Forward_tag` and
  `Infix_tag` sit just below `No_scan_tag` refers to `oldify_one`, which
  no longer relies on it since #14571. There is also a
  "FIXME: not immutable once shortcutting is implemented".
- `runtime/shared_heap.c`: "Allocating an object from a pool" sits above
  forward declarations of the sweep functions.
- `runtime/major_gc.c`: `MARK_STACK_INIT_SIZE`'s comment ("must be larger
  than … POOL_WSIZE") predates mark-stack compression.
  `[caml_final_domain_terminate]` names a function that does not exist.
  The comment above the young-key assertion in `ephe_mark` is garbled
  (see bug 1).

## Dead code

- `caml_shared_unpin` is declared in `shared_heap.h` but never defined.
- `caml_init_major_heap` is empty and has no caller.
- `dom_internal.tid` is written but never read.
- `caml_try_run_on_all_domains_async` is non-static, has no prototype,
  and is used only in `domain.c`.
- `st_bt_lock_release(bool other_threads_waiting)` is called with the
  negation of what its parameter name says.
  The behaviour is correct.

## Stale comments that the branch does fix

The branch corrects about twenty comments made wrong by later changes:

- "new objects are allocated with colour MARKED", wrong since mark delay
  (#13580);
- the claim that every domain starts a new ephemeron round, wrong since
  #14774;
- the claim that allocation statistics are not orphaned, wrong since
  #15092;
- the compaction header ("free all but one pool");
- the "Sweep global pools" label, which actually covers large
  allocations;
- the backup-thread state diagram;
- the size unit of `caml_set_minor_heap_size` (words, not bytes);
- several references to functions that have been renamed.

`git diff` on the branch shows each one.
