# 9. Ephemerons, finalisers and other special objects

Most blocks need nothing from the collector beyond "trace the fields".
This chapter covers the objects that do. Ephemerons and weak arrays hold
references that the collector must treat as weak; deciding which of them
survive needs extra marking rounds coordinated across domains, and a
cleaning pass once marking is over. Finalisers must be detected at precise
points of the major cycle. Lazy values change their tag while a marker may
be writing their colour. Custom blocks carry C finalisers and report
memory held outside the heap. Statmemprof tracks sampled blocks without
keeping them alive. The common thread is that each mechanism needs a
moment at which the fate of an object is final, and must stay correct
while mutators on other domains keep running until that moment.

**Source files:** [`runtime/weak.c`](src:runtime/weak.c),
[`runtime/caml/weak.h`](src:runtime/caml/weak.h),
[`runtime/major_gc.c`](src:runtime/major_gc.c) (ephemeron marking, phases),
[`runtime/minor_gc.c`](src:runtime/minor_gc.c),
[`runtime/finalise.c`](src:runtime/finalise.c),
[`runtime/caml/finalise.h`](src:runtime/caml/finalise.h),
[`runtime/obj.c`](src:runtime/obj.c),
[`stdlib/camlinternalLazy.ml`](src:stdlib/camlinternalLazy.ml),
[`runtime/custom.c`](src:runtime/custom.c),
[`runtime/memprof.c`](src:runtime/memprof.c).

## 9.1 Ephemerons and weak arrays

An ephemeron ([Hayes 1997](https://doi.org/10.1145/263698.263733)) has one or more keys and one data field. It does not keep
its keys alive. It keeps its data alive only while the ephemeron itself
and all of its (non-empty) keys are alive through other paths. A key or
data field is **empty** if it was never set, was unset, or was erased by
the collector. When a key dies, the collector erases the key and the
data; we call this **cleaning** the ephemeron. A weak array is an
ephemeron whose data is always empty.

An ephemeron is a block with [`Abstract_tag`](sym:Abstract_tag), so the
ordinary marker never looks inside it (see [Chapter 2](02-values.md)).
Its layout is fixed in [`weak.h`](src:runtime/caml/weak.h):

```text
field 0   link   next ephemeron in the owning domain's list (not a value)
field 1   data   CAML_EPHE_DATA_OFFSET
field 2.. keys   CAML_EPHE_FIRST_KEY
```

An empty field holds [`caml_ephe_none`](sym:caml_ephe_none), a pointer to a
static block whose header has colour NOT_MARKABLE, so the marker ignores
it. [`caml_ephe_create`](sym:caml_ephe_create) always allocates the block
directly in the major heap with `caml_alloc_shr` and links it onto the
creating domain's list. There are no young ephemerons, though keys and
data may be young.

**Public and runtime interfaces.** Since OCaml 4.14 the public
`Ephemeron` API is immutable: `Ephemeron.K1.make key data` builds an
ephemeron, and `K1.query eph key` returns the data if the stored key is
physically equal to `key`. The runtime still provides mutable primitives
(`caml_ephe_set_key`, `caml_ephe_get_data`, `caml_ephe_blit_key` and so
on). `Weak` and `Obj.Ephemeron` expose them directly, and `K1.make` is
itself written with them. The collector must therefore support arbitrary
reads and writes of keys and data at any point of the cycle. The
`get_copy` variants, which used to copy the value out, are now aliases of
the plain getters: copying a continuation was unsafe
([#14988](https://github.com/ocaml/ocaml/pull/14988)), and they are
deprecated ([#15064](https://github.com/ocaml/ocaml/pull/15064)).

## 9.2 Per-domain ephemeron lists

Following the paper, each domain owns the ephemerons it creates and
processes them itself, so ephemeron marking needs no locks on the
ephemerons. The per-domain state is
[`struct caml_ephe_info`](sym:runtime/caml/weak.h:caml_ephe_info),
reached through `Caml_state->ephe_info`:

- the **live list** holds ephemerons whose fate has been decided in this
  cycle (their data is marked), and every ephemeron created since
  marking started;
- the **todo list** holds ephemerons still to be decided (during
  marking) or still to be cleaned (during `Phase_sweep_ephe`);
- `round` and `cursor` record this domain's progress in ephemeron
  marking (next section).

The lists are threaded through field 0 of the ephemerons themselves.
New ephemerons go on the live list. When marking starts,
[`prepare_for_ephe_marking`](sym:prepare_for_ephe_marking), called from
[`caml_mark_roots_stw`](sym:caml_mark_roots_stw), moves the live list to
the todo list. An ephemeron created during marking therefore stays on
the live list, and its data is never examined by ephemeron marking. This
is safe because its data was supplied by the mutator, and every value the
mutator holds during marking ends up marked: it was either reachable in
the snapshot, or obtained from an ephemeron getter, which darkens
([9.5](#95-ephemerons-and-the-mutator)), or allocated after marking
started. Dead keys are still erased when the ephemeron is cleaned.

## 9.3 Marking rounds and termination

The data of an ephemeron is marked only by
[`ephe_mark`](sym:ephe_mark). It walks the domain's todo list and, for
each ephemeron that is marked and whose keys are all marked (or
immediate or empty), darkens the data and moves the ephemeron to
the live list. Ephemerons with an unmarked key stay on the todo list.

Marking a data value can mark keys of other ephemerons, on this domain
or on another. One pass is therefore not enough, and ephemeron marking
proceeds in global **rounds**. The state is
[`ephe_round_info`](sym:ephe_round_info), updated under `ephe_lock` or
inside a barrier:

- `round`, the current round number, set to 1 when marking starts;
- `num_domains_todo`, the number of domains whose todo list is not
  empty. A domain whose list empties leaves the protocol for the rest of
  the cycle ([`ephe_todo_list_emptied`](sym:ephe_todo_list_emptied));
- `num_domains_done`, the number of those domains that have walked their
  whole todo list in the current round and finished with an empty mark
  stack ([`record_ephe_marking_done`](sym:record_ephe_marking_done)).

A new round begins in [`ephe_next_round`](sym:ephe_next_round), which
resets `num_domains_done` to 0 and increments `round`. It is called by
[`mark`](sym:runtime/major_gc.c:mark) in the domain that empties its
mark stack while `num_domains_to_mark` is 1, that is, by the *last*
domain to finish marking, and before that domain decrements the counter.
So no domain can observe "all marking finished" together with a stale
round. A slice runs `ephe_mark` only when its todo list is not empty and
the global round is ahead of the domain's own `round`.

Any darkening, by the collector, the write barrier, or an ephemeron
getter ([9.5](#95-ephemerons-and-the-mutator)), goes through
[`caml_darken`](sym:caml_darken). On a domain that had finished marking,
it increments `num_domains_to_mark` and clears the domain's
`marking_done` flag. When that new marking ends, the last domain to
finish starts another round, which invalidates every domain's "done" for
the previous one. Ephemeron marking is therefore complete when

```text
num_domains_to_mark == 0  &&  num_domains_done == num_domains_todo
```

because then every domain with undecided ephemerons has examined all of
them since the last marking work ended. The phase-change predicates
([`is_complete_phase_sweep_and_mark_main`](sym:is_complete_phase_sweep_and_mark_main),
[`is_complete_phase_mark_final`](sym:is_complete_phase_mark_final)) test
this, and [`stw_try_complete_gc_phase`](sym:stw_try_complete_gc_phase)
tests it again inside a global barrier, since a mutator may create mark
work at any moment before it stops (Note [Termination detection]). A
round needs new marking work, which marks at least one block, so the
process terminates.

Two details keep the number of rounds small. When `ephe_mark` darkens a
data value, it immediately marks what the value reaches, as far as the
budget allows (`mark(budget, MARK_NO_FINISH)`), so ephemerons later in
the same list whose keys become marked succeed in the same round
([#14688](https://github.com/ocaml/ocaml/pull/14688)). And because
`ephe_mark` reverses the list onto the live list and
[`ephe_sweep`](sym:ephe_sweep) reverses it again, ephemerons end up
sorted in the order in which their data was found alive. In a stable
program one round usually suffices. A per-domain `cursor` lets a walk
stop when the slice budget runs out and resume in the next slice, if the
round has not changed.

Ephemeron marking also continues in `Phase_mark_final`
([`caml_ephe_marking_ongoing`](sym:caml_ephe_marking_ongoing)), because
darkening `Gc.finalise` values there may mark keys
([9.8](#98-finalisers)). The protocol is summarised in Note [Ephemeron
marking rounds].

**Comparison with the paper.** Figure 7 of the paper increments
`gEpheRound` and resets `gNumDomsMarkedEphe` *whenever a domain empties
its mark stack* (lines 8–9), and completes when `gNumDomsMarkedEphe`
reaches `gNumDoms`. The idea of rounds without synchronisation between
them, and the final re-check in a barrier, are unchanged. Three things
differ:

- A round begins only when *all* domains have finished marking
  ([#14774](https://github.com/ocaml/ocaml/pull/14774)). In the paper's
  scheme a domain that finishes early starts a round that other domains
  join while their marking is incomplete, and each further domain that
  finishes starts yet another one.
- The count is over domains with a non-empty todo list, not over all
  domains, so domains without ephemerons never hold up termination.
- Ephemeron marking is incremental within a round (the cursor), and data
  is marked eagerly as described above. The term "round" itself
  replaced "cycle" in the code in
  [#13629](https://github.com/ocaml/ocaml/pull/13629).

## 9.4 Cleaning in Phase_sweep_ephe

When marking (including ephemeron marking) is complete, the cycle enters
`Phase_sweep_ephe`. At that point the set of marked objects is final:
an UNMARKED object is dead. In the STW section that changes the phase,
every domain appends its live list to its todo list
([`prepare_for_ephe_sweeping`](sym:prepare_for_ephe_sweeping)), and
`num_domains_to_ephe_sweep` is set to the number of domains.
In its slices, each domain then runs [`ephe_sweep`](sym:ephe_sweep). An
unmarked ephemeron is dead and is simply dropped from the list; the
sweeper frees it in the next cycle. A marked one is cleaned by
[`caml_ephe_clean`](sym:caml_ephe_clean), which replaces every unmarked
key by `caml_ephe_none` and, if any key died, empties the data, and is
then pushed back onto the live list. A domain whose todo list is empty
decrements `num_domains_to_ephe_sweep`; the cycle can end when it reaches
0 ([`is_complete_phase_sweep_ephe`](sym:is_complete_phase_sweep_ephe)).

Cleaning cannot mark anything, so unlike marking it needs no rounds.
The paper's `SWEEP_EPHE` phase could be skipped by programs without
ephemerons. The code always passes through `Phase_sweep_ephe`, which
also detects `Gc.finalise_last` values ([9.8](#98-finalisers)); a domain
with nothing to clean leaves it at once.

Cleaning and marking both short-circuit keys that are forced lazy values
(`Forward_tag` blocks, [9.9](#99-lazy-values)), replacing the key by the
value it holds, with the same exceptions as the minor collector.

## 9.5 Ephemerons and the mutator

The getters and setters in [`weak.c`](src:runtime/weak.c) run while other
domains mark and clean. They keep three properties, stated in
Note [Ephemerons and the mutator].

**Reads darken.** While marking is in progress,
[`ephe_get_field`](sym:ephe_get_field) darkens the key or data before
returning it. This is the paper's "get_key returns a strong reference
obtained by marking the key", extended to `get_data`. Once the mutator
holds a value obtained from an ephemeron, it may store it anywhere, and
the value will be marked whatever happens to the ephemeron. Darkening can
create mark work after the domain finished marking, which is why the
termination test of 9.3 must be re-checked.

**Writes need no deletion barrier.**
[`ephe_modify`](sym:ephe_modify) records young values for the minor
collector ([9.6](#96-ephemerons-at-minor-gc)) but never darkens the
value it overwrites, unlike [`caml_modify`](sym:caml_modify) (see
[Chapter 5](05-write-barrier.md)). Keys are weak, so losing an
overwritten key is always allowed. An overwritten data value that the
mutator never read was reachable, if at all, only through this
ephemeron; losing it is exactly the weak semantics. If the mutator did
read it during marking, the read darkened it. The value written needs
nothing either: the mutator holds it, so the snapshot already covers it.
The one primitive that moves a value without the mutator reading it is
[`caml_ephe_blit_data`](sym:caml_ephe_blit_data), which copies data
from one ephemeron to another. The destination may already be on the
live list, which `ephe_mark` does not revisit, so the copied data could
stay unmarked behind live keys. It therefore darkens the data itself.

**Cleaning appears atomic.** In `Phase_sweep_ephe` ephemerons are
cleaned incrementally, but a getter must not return a dead key or data,
since the sweeper of the next cycle will free it. Every accessor
therefore cleans before it reads or writes. For a key,
[`do_check_key_clean`](sym:do_check_key_clean) tests only that key and
erases it (and the data) if it is dead. For the data, whose fate depends
on every key, [`caml_ephe_clean`](sym:caml_ephe_clean) cleans the whole
ephemeron. The blit primitives clean only what they need
([#15033](https://github.com/ocaml/ocaml/pull/15033)), with one slip: a key
blit asks whether the destination has data with
[`caml_ephe_check_data`](sym:caml_ephe_check_data), which cleans the
whole destination ephemeron in `Phase_sweep_ephe`, so a blit costs time
proportional to the destination's number of keys. The development version
after 5.6 reads the data field directly
([#15143](https://github.com/ocaml/ocaml/pull/15143)).

## 9.6 Ephemerons at minor GC

Ephemeron fields are not recorded in the ordinary remembered set.
Instead, a store of a young value into an ephemeron field records the
pair (ephemeron, offset) in the storing domain's **ephe_ref table**
([`add_to_ephe_ref_table`](sym:add_to_ephe_ref_table); the write side is
[`ephe_write_barrier`](sym:ephe_write_barrier)). The minor collector
(see [Chapter 6](06-minor-gc.md)) processes this table in
[`oldify_mopup`](sym:oldify_mopup):

- A data field pointing into a minor heap is promoted unconditionally.
  Whether the data is live depends on the ephemeron and all its keys,
  which may involve other domains, so this hard case is left to the major
  collector.
- A key that points into the collecting domain's *own* minor heap, and
  whose target has not been promoted yet, is **locked**: the field is
  set by CAS to [`caml_ephe_locked`](sym:caml_ephe_locked), another static
  NOT_MARKABLE block, and the original pointer is saved in the table
  entry.
- Any other key, for example one pointing into another domain's minor
  heap, is promoted.

After the minor collection's final barrier, when every domain has
finished promoting, [`ephe_clean_minor`](sym:ephe_clean_minor) unlocks
the keys. If the key's block was promoted through some other path, the
field receives the new address. Otherwise the key is dead: the field
becomes `caml_ephe_none` and the data is emptied. A young value reachable
only through ephemeron keys is therefore collected by the minor
collector, not promoted and left for the major one
([#13643](https://github.com/ocaml/ocaml/pull/13643)).

Only the own minor heap may be examined after the barrier, because other
domains start reusing their minor heaps as soon as they leave it; a
"promoted" header read there would be meaningless. The same rule shapes
the other post-barrier steps of this chapter (custom blocks, finalisers,
memprof).

```text
minor GC (STW)                                     after the barrier
------------------------------------------------   ----------------------
key k in own minor heap, not promoted:             k promoted?
  CAS field := caml_ephe_locked, save k              yes: field := new k
data, or key elsewhere: promote                      no:  field := none,
                                                          data  := none
```

Between leaving the barrier and unlocking, the domain's ephemerons are
visible to mutators and major slices on other domains, which may already
be running. Every key read in the mutator goes through
[`Ephe_key`](sym:Ephe_key) or
[`caml_ephe_await_key`](sym:caml_ephe_await_key), which spin while the
key is locked. Only the minor collector locks keys, so after one
successful read a domain may read the same key again without checking,
until its next allocation. `ephe_mark` reads keys with a plain load and
may see a locked key; because its header is NOT_MARKABLE it counts as a
live key, which only keeps the data alive for one more round. The
details are in Note [Ephemerons at minor GC].

## 9.7 Orphaned ephemerons

When a domain terminates (see [Chapter 3](03-domains.md)), it can no
longer take part in rounds.
[`caml_orphan_ephemerons`](sym:caml_orphan_ephemerons) handles its
lists according to the phase:

- During marking, it forces every ephemeron on its todo list, and the
  data, to be alive for this cycle (`ephe_mark` with
  `EPHE_MARK_FORCE_ALIVE`) and leaves the protocol. This is conservative:
  keys that are dead are still erased in `Phase_sweep_ephe`.
- During `Phase_sweep_ephe`, it cleans its todo list itself and
  decrements `num_domains_to_ephe_sweep`.

It then appends its live list to a global orphan list. Another domain
adopts it in [`adopt_orphaned_work`](sym:adopt_orphaned_work), which runs
when roots are marked and at the start of every major slice. Every
phase-completion predicate requires the orphan list to be empty, so
orphaned ephemerons are always adopted within the cycle in which they
were orphaned, while they are still MARKED (Note [Orphaned work never
outlives a cycle]). The paper mentions only the global list; the forced
marking and the cycle bound are later additions.

## 9.8 Finalisers

`Gc.finalise f v` calls `f v` some time after `v` becomes unreachable;
`f` receives `v` and may make it reachable again. `Gc.finalise_last f v`
calls `f ()` after `v` becomes unreachable for good; `f` never sees `v`,
and every weak pointer and ephemeron that referred to `v` has been
cleared first. The two kinds therefore have to be detected at different
moments of the cycle.

**Data structures.** Each domain has a
[`struct caml_final_info`](sym:runtime/caml/finalise.h:caml_final_info)
with two **finalisable sets**, `first` (for `Gc.finalise`) and `last`
(for `Gc.finalise_last`), each an array of (function, value) pairs. The
array is split at two indices: `[0, old)` holds values known to be in the
major heap, `[old, young)` the values registered since the last minor
collection. The domain also has a **finalising set**, a list of chunks
holding the finalisers that are due and waiting to run.
[`generic_final_register`](sym:generic_final_register) refuses
immediates and lazy values (`Lazy_tag`, `Forcing_tag`, `Forward_tag`):
the minor collector may replace a pointer to a `Forward_tag` block by
its contents, so the identity of a lazy value is not stable.

**Roots.** Finaliser functions are strong roots
([`caml_final_do_roots`](sym:caml_final_do_roots)), and so are both
fields of everything in the finalising set. The finalised values are
not roots when marking starts (the `do_final_val` argument of
[`caml_do_roots`](sym:caml_do_roots) is 0), so their own reachability
decides when the finaliser is due.

**When each kind is detected.**

```text
Phase_sweep_and_mark_main   marking and ephemeron rounds reach a fixpoint
        |
Phase_mark_final            each domain, once: caml_final_update_first
                              UNMARKED values of [first] -> finalising set,
                              and darkened (resurrected for this cycle)
                            marking and ephemeron rounds resume, then
                            reach a fixpoint again
        |
Phase_sweep_ephe            each domain, once: caml_final_update_last
                              UNMARKED values of [last] -> finalising set,
                              with the value replaced by ()
                            ephemerons cleaned
        |
end of cycle
```

[`caml_final_update_first`](sym:caml_final_update_first) runs in the
first non-opportunistic slice a domain performs in `Phase_mark_final`. Each domain does it
once; `num_domains_to_final_update_first` counts down, and
`Phase_mark_final` ends only when it is 0 and marking has finished again.
The darkened values, and everything they reach, survive the cycle, so
`f` can safely receive its argument.
[`caml_final_update_last`](sym:caml_final_update_last) runs in
`Phase_sweep_ephe`, when nothing can be marked any more, and the cycle
cannot end until every domain has done it
(`num_domains_to_final_update_last`). A value detected this way is never
resurrected. Any ephemeron that refers to it has been cleaned, or will
appear cleaned to the mutator (9.5), before the finaliser can run.

The paper detects `finalise` values "when gNumDomsToMark first goes to 0,
but before any of the domains start marking ephemerons". In the code,
`Phase_mark_final` starts only after the ephemeron fixpoint, and
ephemeron marking continues inside it. The counters start at the number
of domains and count down, and can go up again: when a domain is created
or adopts orphaned finalisers.

**Young values.** Values in `[old, young)` may be young. The minor
collector treats `first` conservatively: both function and value are
promoted unconditionally
([`caml_final_do_young_roots`](sym:caml_final_do_young_roots)), so a
young `Gc.finalise` value always survives its first minor collection.
For `last` only the function is promoted. After the minor collection's
final barrier,
[`generic_final_minor_update`](sym:generic_final_minor_update) moves the
finalisers of young `last` values that were not promoted straight to the
finalising set, and replaces the others by their new addresses
([#12001](https://github.com/ocaml/ocaml/pull/12001) moved this after the
barrier). `caml_final_empty_young` then sets `old = young`.
`generic_final_update` looks only at `[0, old)`, so values registered
since the last minor collection are treated as live by the major update.

**Orphaning.** A terminating domain hands its `caml_final_info` to the
global orphan list
([`caml_orphan_finalisers`](sym:caml_orphan_finalisers)) and installs an
empty one. This is only allowed in `Phase_sweep_main` or
`Phase_sweep_and_mark_main`, before any finaliser update of the cycle;
otherwise the domain first forces the cycle to finish. While the handover
is in progress, `num_domains_orphaning_finalisers` keeps the collector
from entering `Phase_mark_final`
([#12710](https://github.com/ocaml/ocaml/pull/12710)). The adopting
domain merges the finalisable sets into its own
([`caml_final_merge_finalisable`](sym:caml_final_merge_finalisable)),
appends the finalising set, and re-increments its update counters if it
had already done its updates in this cycle.

**Running finalisers.** Finalisers never run inside the collector. A
domain that has queued some sets its "action pending" flag, and
[`caml_final_do_calls_res`](sym:caml_final_do_calls_res) runs them from
`caml_do_pending_actions_res` at the next safepoint, after signal
handlers and memprof callbacks
([#11190](https://github.com/ocaml/ocaml/pull/11190)). They run on the
domain that owns the `caml_final_info` (the registering domain, or the
one that adopted its finalisers), one at a time: a flag prevents
re-entrance, and `Gc.finalise_release` clears it from inside a finaliser.
Note [Finalisers and GC phases] summarises the invariants.

## 9.9 Lazy values

A value of type `'a Lazy.t` is represented in one of three ways:

```text
Lazy_tag     (246)  field 0: closure computing the value   unforced
Forcing_tag  (244)  field 0: ()                            being forced
Forward_tag  (250)  field 0: the value                     forced
or the value itself, when the compiler can build it eagerly
```

`Lazy.force` is inlined by the compiler. It reads the tag with
[`caml_obj_tag`](sym:caml_obj_tag), returns field 0 of a `Forward_tag`
block, calls `force_lazy_block` for `Lazy_tag` and `Forcing_tag`, and
otherwise returns the value. The tag is read with an acquire load
([`obj_tag`](sym:obj_tag)), which pairs with the CAS that installs
`Forward_tag`, so a reader that sees the tag also sees the result in
field 0.

**Forcing.** The protocol is in
[`camlinternalLazy.ml`](src:stdlib/camlinternalLazy.ml#text=let force_gen_lazy_block)
and [`obj.c`](src:runtime/obj.c):

1. `update_to_forcing` changes the tag from `Lazy_tag` to
   `Forcing_tag` with a CAS
   ([`caml_lazy_update_to_forcing`](sym:caml_lazy_update_to_forcing)).
   If the tag was not `Lazy_tag`, the block is being forced by someone
   else, or by this very computation, and `Lazy.Undefined` is raised.
2. Field 0 is set to `()`, releasing the closure.
3. The closure runs. On success its result is stored in field 0 and the
   tag becomes `Forward_tag`
   ([`caml_lazy_update_to_forward`](sym:caml_lazy_update_to_forward)). On
   an exception `e`, field 0 becomes `fun () -> raise e` and the tag goes
   back to `Lazy_tag`
   ([`caml_lazy_reset_to_lazy`](sym:caml_lazy_reset_to_lazy)), so a later
   force raises `e` again.

All three tag changes go through
[`obj_update_tag`](sym:obj_update_tag): a CAS loop on the header word
that retries while the tag is still the expected one, since the CAS can
fail merely because a marker changed the colour bits. When the domain is
alone there is no concurrent marker, and a plain store is used.

Concurrent forcing from two domains, two systhreads or two fibers raises
`Undefined` in the loser, exactly like recursive forcing. The paper's
design stored the forcing domain's identifier in field 0 to tell the two
cases apart, and offered `Lazy.try_force` for busy-waiting memoisation.
Neither exists: the semantics were simplified before OCaml 5.0
(ocaml-multicore PR 760). Programs that need blocking concurrent
initialisation use `Lazy.Mutexed`
([#14393](https://github.com/ocaml/ocaml/pull/14393)).

**The collector's side.** Tag and colour share the header word, so a
marker that writes the colour with a plain store could overwrite a tag
change made concurrently by `Lazy.force`, for example resurrecting
`Lazy_tag` on a block already forced. [`mark_header`](sym:mark_header)
therefore uses a CAS for `Lazy_tag` and `Forcing_tag` headers and
retries with the new header on failure; other tags use a relaxed store.
Since [#14816](https://github.com/ocaml/ocaml/pull/14816) every darkening
path, including the write barrier's `caml_darken`, goes through
`mark_header` (a regression in it was fixed by
[#14856](https://github.com/ocaml/ocaml/pull/14856)). See Note [Marking
lazy values].

**Short-circuiting.** A pointer to a `Forward_tag` block may be replaced
by the block's field 0, saving an indirection. OCaml 5 does this in only
two places:

- the minor collector, in [`oldify_one`](sym:oldify_one);
- the processing of ephemeron keys, in `ephe_mark` and `caml_ephe_clean`.

The major marker never short-circuits, because it runs concurrently with
mutators: rewriting a field of a shared object would race with
`caml_modify`. The minor collector runs in an STW section, and
`Forward_tag` is final (no transition leaves it), so no mutator can
change what it sees. Both places refuse to short-circuit when field 0 is
itself a `Forward_tag`, `Lazy_tag`, `Forcing_tag` or (with flat float
arrays) `Double_tag` block, which would change the representation. A
consequence for mutator code is that the result of a tag test must not
be kept across a safepoint, as the comment in `force_gen` explains.

## 9.10 Custom blocks

A **custom block** ([`Custom_tag`](sym:Custom_tag)) holds raw data and a
pointer to a C `struct custom_operations`, which may include a finaliser.
The collector does not scan it, but must call its finaliser when it dies
and should account for any memory or other resource it holds outside the
heap.

**Placement.** [`alloc_custom_gen`](sym:alloc_custom_gen) allocates a
custom block in the minor heap when it is small and its declared
out-of-heap size `mem` is at most `custom_minor_max_size`
(`caml_custom_minor_max_bsz`). In that case, if the block has a finaliser
or `mem != 0`, it is recorded in the domain's **custom table**
(`add_to_custom_table`). Otherwise the block goes directly to the major
heap.

**Finalisation.** A young custom block that dies is finalised by the
minor collector: after the final barrier,
[`custom_finalize_minor`](sym:custom_finalize_minor) walks the custom
table and calls `finalize` on every recorded block that was not promoted
([#12439](https://github.com/ocaml/ocaml/pull/12439)). The check must
wait for the barrier, because another domain may promote one of our
blocks from its share of the remembered sets. A dead major custom block
is finalised by the sweeper when it frees the block, in pools and large
allocations alike, and by compaction for blocks in evacuated pools. At
shutdown, `caml_finalise_heap` finalises all remaining custom blocks.
Custom finalisers run inside the collector, so they must not allocate or
otherwise call back into the runtime.

**Pacing.** Memory held outside the heap does not show up as
allocation, so the collector is told about it explicitly.
[`caml_adjust_gc_speed(res, max)`](sym:caml_adjust_gc_speed) adds
`res/max` to the domain's `extra_heap_resources` and requests a major
slice once the sum exceeds 0.2. At the next slice,
[`update_major_slice_work`](sym:update_major_slice_work) converts it into
`extra_work = extra_heap_resources × total work of a cycle` and does
at least that much work, so an accumulated value of 1.0 demands one full
cycle. The minor analogue,
[`caml_adjust_minor_gc_speed`](sym:caml_adjust_minor_gc_speed), requests a
minor collection when `extra_heap_resources_minor` exceeds 1.0.

[`caml_alloc_custom_mem`](sym:caml_alloc_custom_mem) is the interface for
blocks that hold out-of-heap *memory* of `mem` bytes:

- In the minor heap, `mem` is charged to the minor speed against
  `custom_minor_ratio` % of the minor heap. It is charged to the major
  speed only if the block is promoted (in `custom_finalize_minor`), so
  short-lived blocks do not accelerate the major collector.
- The major limit is passed as 0, meaning "compute it when needed":
  [`caml_custom_get_max_major`](sym:caml_custom_get_max_major) returns
  `custom_major_ratio` % of two thirds of the current major heap size.
  Deferring the computation to promotion time stops a growing heap from
  unduly accelerating the collector
  ([#12318](https://github.com/ocaml/ocaml/pull/12318)).
- The block is also reported to statmemprof as an allocation of `mem`
  bytes, so out-of-heap memory appears in profiles.

[`caml_alloc_dependent_memory`](sym:caml_alloc_dependent_memory) is an
older interface for the same purpose, which feeds a separate
`dependent_work` term (see [Chapter 8](08-major-gc.md) and Note [Major
GC pacing]).

## 9.11 Statmemprof

**Statmemprof** samples allocations at a rate chosen by the user, and
calls user callbacks when a sampled block is allocated, promoted and
deallocated. It was disabled in OCaml 5.0 and reconnected to the new
runtime by [#12923](https://github.com/ocaml/ocaml/pull/12923). The
design is documented at length at the top of
[`memprof.c`](src:runtime/memprof.c#text=/* Design); this section covers
its interaction with the collector.

**State.** A sampled block is a **tracked block**, represented by an
entry ([`struct entry_s`](sym:entry_s)) in an entries table. Each
thread has a table for blocks whose allocation callback has not yet
completed; each domain has a table for the rest, plus a list of
**orphaned** tables (from an earlier profile, or adopted from terminated
domains). The profile's configuration is itself a block on the OCaml
heap, so it is kept alive like any value.

**Sampling.** Sampling needs a cheap trigger on the allocation fast path.
[`caml_memprof_set_trigger`](sym:caml_memprof_set_trigger) draws a
geometric random number and sets `memprof_young_trigger` that many words
below `young_ptr`. The domain's `young_limit` is the higher of this and
the ordinary trigger, so the allocation that crosses it fails and enters
the runtime as if the minor heap were full (see
[Chapter 4](04-allocation.md)). `caml_alloc_small_dispatch` then calls
[`caml_memprof_sample_young`](sym:caml_memprof_sample_young). It undoes
the combined allocation, runs the allocation callbacks (which may
allocate and even collect), and redoes the allocation; during the
callbacks the tracked block does not exist yet, and its entry holds an
offset into the combined allocation. Allocations outside the minor heap,
including `caml_alloc_custom_mem`, call
[`caml_memprof_sample_block`](sym:caml_memprof_sample_block), which draws
the number of samples from a binomial distribution. Callbacks run later,
from pending actions, on a thread of the owning domain.

**Tracked blocks are weak.** Profiling must not change a block's
lifetime, so the entry's pointer to its block is weak, while the
callback data (`user_data`) and the configuration are strong roots.
[`caml_memprof_scan_roots`](sym:caml_memprof_scan_roots) visits the block
pointers only when its `weak` argument is true. The minor collector and
the major collector's root marking pass false. Compaction, which moves
blocks, passes true: it must relocate the weak pointers too.

Instead of being scanned, block pointers are updated after each
collection, at a point where the block's fate is final:

- [`caml_memprof_after_minor_gc`](sym:caml_memprof_after_minor_gc) runs
  after the minor collection's final barrier
  ([#14057](https://github.com/ocaml/ocaml/pull/14057)). A young tracked
  block whose header says "promoted" is replaced by its new address and
  becomes due for the promotion callback. Any other young tracked block is
  dead.
- [`caml_memprof_after_major_gc`](sym:caml_memprof_after_major_gc) runs at
  the end of the major cycle, inside `stw_try_cycle_all_domains`, before
  the colours rotate. Marking is complete, so an UNMARKED tracked block is
  dead. The rotation will turn it into GARBAGE for the next sweep, so the
  entry is cleared before the block can be freed.

A dead block's pointer is replaced by `Val_unit` and its deallocation
callback becomes due. No read barrier or darkening is needed, because
memprof never hands the tracked block back to OCaml code. A table only
contains young blocks from its own domain's minor heap, which is what
makes the post-barrier test valid. Note [Memprof tracked blocks are weak]
has the details.

## Changes since the paper

- **Ephemeron rounds.** The paper starts a new round whenever a domain
  empties its mark stack and counts all domains. The code starts one only
  when every domain has finished marking
  ([#14774](https://github.com/ocaml/ocaml/pull/14774)), counts only
  domains with undecided ephemerons, marks incrementally with a cursor,
  and marks preserved data eagerly
  ([#14688](https://github.com/ocaml/ocaml/pull/14688)).
- **Phases.** The paper has `MARK` and `SWEEP_EPHE` and skips the latter
  without ephemerons. The code has four phases and always passes through
  `Phase_sweep_ephe`, which also detects `Gc.finalise_last` values.
- **Getters.** `get_data` darkens as well as `get_key`, and accessors
  clean lazily during `Phase_sweep_ephe`. The public ephemeron API became
  immutable in OCaml 4.14, but the runtime keeps mutable primitives.
- **Minor collection.** The paper does not discuss ephemerons in the
  minor heap. Keys on the collecting domain's own minor heap are locked
  and collected by the minor collector
  ([#13643](https://github.com/ocaml/ocaml/pull/13643)).
- **Orphans.** Orphaned ephemerons are forced alive if marking is in
  progress, and must be adopted within the cycle.
- **Finalisers.** `Gc.finalise` values are detected after the ephemeron
  fixpoint, not before ephemeron marking. Young `Gc.finalise_last` values
  can be finalised by the minor collector. Counters count down and can
  increase. Orphaning is restricted to the first two phases
  ([#12710](https://github.com/ocaml/ocaml/pull/12710)).
- **Lazy values.** No domain identifier in field 0 and no
  `Lazy.try_force`; concurrent forcing raises `Undefined`. `Lazy.Mutexed`
  exists instead ([#14393](https://github.com/ocaml/ocaml/pull/14393)). The
  marker's CAS covers every darkening path only since
  [#14816](https://github.com/ocaml/ocaml/pull/14816).
- **Short-circuiting.** The paper describes stock OCaml, where the
  collector may short-circuit any `Forward` pointer. In OCaml 5 only the
  minor collector and ephemeron key processing do.
- **Not in the paper.** Custom-block accounting and statmemprof.

## Notes in the source

- Note [Ephemeron marking rounds] (`runtime/caml/weak.h`) — rounds,
  counters and the termination test of ephemeron marking.
- Note [Ephemerons and the mutator] (`runtime/weak.c`) — reads darken,
  writes need no deletion barrier, cleaning appears atomic.
- Note [Ephemerons at minor GC] (`runtime/weak.c`) — the ephe_ref table,
  unconditional data promotion, locked keys.
- Note [Finalisers and GC phases] (`runtime/finalise.c`) — when
  `Gc.finalise` and `Gc.finalise_last` values are detected, young values,
  orphaning.
- Note [Marking lazy values] (`runtime/major_gc.c`) — the marker's CAS on
  lazy headers, and why only the minor collector short-circuits.
- Note [Memprof tracked blocks are weak] (`runtime/memprof.c`) — weak
  block pointers, updated after each collection.
- Note [Orphaned work never outlives a cycle] (`runtime/major_gc.c`) —
  adoption of orphaned ephemerons and finalisers.
- Note [Termination detection] (`runtime/major_gc.c`) — the counters and
  barriers that end each phase.
