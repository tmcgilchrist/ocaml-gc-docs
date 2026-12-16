# 13. The paper and the implementation

*Retrofitting Parallelism onto OCaml* (ICFP 2020) is still the best
introduction to the OCaml 5 collector, and most of its central ideas
survive. Much of the detail, however, has been redesigned since: the
order of operations in a cycle, the pacing model, the ephemeron
algorithm, lazy values, the allocator's free lists, the limits on
domains, and the absence of compaction. This chapter lists what has
changed up to the OCaml 5.6 branch (the pre-release of 5.6.0), which
this edition describes, with the pull requests responsible, so that a
reader who knows the paper can update their picture. Each item points to
the chapter that describes the design as it is in that branch.

## 13.1 What has stayed

- **Two generations, with promotion on every minor collection.** The
  minor heap is emptied completely by every minor collection; nothing ages
  (paper §2).
- **The VCGC colour scheme.** The colours MARKED, UNMARKED and GARBAGE
  rotate at the end of each cycle, so that marking and sweeping act on
  disjoint sets of objects and never need a phase barrier between them
  (paper §3.2). See [Chapter 8](08-major-gc.md).
- **Per-domain mark stacks instead of a grey colour**, idempotent marking
  and disjoint sweeping (paper §3.2).
- **A deletion barrier and snapshot-at-the-beginning**, with no read
  barrier (paper §3.1). See [Chapter 5](05-write-barrier.md).
- **A Streamflow-style allocator**: domain-local pools carved into
  equal-sized slots, size classes up to 128 words, large objects from
  `malloc`, and orphaning of pools when a domain terminates (paper §3.3).
  See [Chapter 7](07-major-heap.md).
- **The stop-the-world parallel minor collector of §4.4**, including the
  intermediate "in progress" header state that serialises two domains
  promoting the same object, the static division of the remembered sets
  between domains, and the fast path for a single domain. See
  [Chapter 6](06-minor-gc.md).
- **Ephemeron marking in rounds** without a barrier per round, and
  per-domain finaliser tables processed at fixed points in the cycle
  (paper §5.1–5.2). See [Chapter 9](09-weak-final-lazy.md).

## 13.2 The design that was not taken

The paper's §4.3 describes a concurrent minor collector. Each domain has
a private minor heap, pointers from one minor heap into another are
forbidden, and a read barrier detects when a domain reaches into another
domain's minor heap and asks that domain to promote the object. The paper
itself reports that the stop-the-world alternative was faster "in almost
all circumstances" and that the read barrier would have broken the C API
(§1.3, §7). The concurrent collector was disabled in the Multicore OCaml
repository in October 2019, before the paper was published (commit
`f870c16244`), and its code was removed in July 2020 (ocaml-multicore#368).
The `Gc.promote_to` primitive it needed was removed in March 2021
(ocaml-multicore#489). OCaml 5.0 shipped only the §4.4 design, and there
is no read barrier anywhere in the runtime.

## 13.3 Differences by topic

| Topic | Paper | OCaml 5.6 | Main PRs | Chapter |
|---|---|---|---|---|
| Start of a cycle | after the colour rotation, every domain immediately marks its roots | the cycle starts with a **sweep-only phase**; roots are marked later, inside a minor collection, and an **idle** sub-state waits for enough GC work to accumulate before marking starts | [#13580](https://github.com/ocaml/ocaml/pull/13580) (5.5), [#14365](https://github.com/ocaml/ocaml/pull/14365) (5.5) | [8](08-major-gc.md) |
| Allocation colour | always Marked | UNMARKED before marking starts, MARKED after | [#13580](https://github.com/ocaml/ocaml/pull/13580) | [8](08-major-gc.md) |
| Phases | MARK and SWEEP_EPHE (Fig. 7) | four phases: `Phase_sweep_main`, `Phase_sweep_and_mark_main`, `Phase_mark_final`, `Phase_sweep_ephe`; at least four STW synchronisations per cycle, where Fig. 3 has one | [#13580](https://github.com/ocaml/ocaml/pull/13580) | [8](08-major-gc.md) |
| Pacing | each domain does work proportional to its own allocation; large pauses blamed on pacing (§6.1.2) | global allocation and work counters: work done by any domain counts towards every domain's slice target, so domains share the work whoever allocated; slices are split into bounded chunks; a ramp-up mode suspends pacing | [#11903](https://github.com/ocaml/ocaml/pull/11903) (5.1), [#11750](https://github.com/ocaml/ocaml/pull/11750) (5.1), [#13736](https://github.com/ocaml/ocaml/pull/13736), [#13300](https://github.com/ocaml/ocaml/pull/13300) (5.4) | [8](08-major-gc.md) |
| Major slice trigger | at each minor collection | when half of the minor heap arena has been used; minor collections and major slices are independent | [#11750](https://github.com/ocaml/ocaml/pull/11750) (5.1) | [4](04-allocation.md) |
| Mark stack | a stack of grey objects | a stack of *field ranges*; on overflow, entries are compressed into a bitmap; a prefetch ring buffer hides cache misses | [#11284](https://github.com/ocaml/ocaml/pull/11284) (5.1), [#11827](https://github.com/ocaml/ocaml/pull/11827) (5.1), [#13582](https://github.com/ocaml/ocaml/pull/13582) (5.4), [#14570](https://github.com/ocaml/ocaml/pull/14570) (5.6) | [8](08-major-gc.md) |
| Ephemerons | mutable API; any domain emptying its mark stack starts a new round | immutable public API; a new round starts only when *all* domains have finished marking; the minor collector can now clear ephemerons | [#10737](https://github.com/ocaml/ocaml/pull/10737) (4.14), [#13643](https://github.com/ocaml/ocaml/pull/13643) (5.4), [#14774](https://github.com/ocaml/ocaml/pull/14774) (5.6), [#14657](https://github.com/ocaml/ocaml/pull/14657) (5.6) | [9](09-weak-final-lazy.md) |
| Finalisers | `finalise` values handled when marking first completes, `finalise_last` after SWEEP_EPHE | the same idea with explicit phases (`Phase_mark_final`) and a protocol for orphaning finalisers of terminating domains | [#12710](https://github.com/ocaml/ocaml/pull/12710) | [9](09-weak-final-lazy.md) |
| Lazy values | `Forcing` tag holding the forcing domain's id; `Lazy.try_force` | no domain id and no `try_force`: any concurrent or recursive forcing raises `Lazy.Undefined`; `Lazy.Mutexed` for blocking initialisation; the marker's CAS on lazy headers now covers every marking path | ocaml-multicore#760, [#14043](https://github.com/ocaml/ocaml/pull/14043) (5.5), [#14816](https://github.com/ocaml/ocaml/pull/14816) (5.6) | [9](09-weak-final-lazy.md) |
| Fibers | a fiber being scanned is "locked"; a mutator wanting to switch to it spins | the lock is the continuation's colour, set to NOT_MARKABLE by a CAS; the resuming mutator scans the stack itself if no one has; continuations hold one field | [#12969](https://github.com/ocaml/ocaml/pull/12969) (5.2), [#12735](https://github.com/ocaml/ocaml/pull/12735) (5.2), [#14469](https://github.com/ocaml/ocaml/pull/14469) (5.6) | [10](10-fibers.md) |
| Minor heap layout | power-of-two aligned arenas with a guard area (for the read barrier); maximum size and domain count fixed at build time | one contiguous reservation of `max_domains` slots, re-reserved at run time if a domain asks for a larger minor heap; no alignment requirement | [#11082](https://github.com/ocaml/ocaml/pull/11082), [#13272](https://github.com/ocaml/ocaml/pull/13272) (5.3) | [4](04-allocation.md) |
| Number of domains | fixed at build time (128) | run-time parameter `d`, default 128 on 64-bit, at most 4096 | [#13272](https://github.com/ocaml/ocaml/pull/13272) (5.3) | [3](03-domains.md) |
| Interrupts | a multiple-producer single-consumer queue per domain | one pending-interrupt flag per domain and a single global STW request | ocaml-multicore#583 | [3](03-domains.md) |
| Blocking sections | not discussed | a **backup thread** per domain answers STW requests while the domain's thread is blocked; waits use futexes | ocaml-multicore#356, [#12579](https://github.com/ocaml/ocaml/pull/12579) (5.3) | [3](03-domains.md) |
| Opportunistic work | while yielding (`cpu_relax`) and while waiting to enter an STW section | only while waiting in STW sections; `Domain.cpu_relax` answers pending interrupts but does no marking or sweeping of its own | — | [3](03-domains.md), [8](08-major-gc.md) |
| Free slots in pools | free list threaded through object headers, "blue" colour | run-length-encoded free runs with NOT_MARKABLE headers; no free colour | [#13616](https://github.com/ocaml/ocaml/pull/13616) (5.5) | [7](07-major-heap.md) |
| Size classes | under 10% waste | regenerated with a 10.1% bound; slot sizes of 16 and 32 words are always present, so that contended atomics (`Atomic.make_contended`) can be aligned to cache lines | [#12212](https://github.com/ocaml/ocaml/pull/12212) (5.2) | [7](07-major-heap.md) |
| Compaction | none (§7) | parallel, stop-the-world, explicit (`Gc.compact`) | [#12193](https://github.com/ocaml/ocaml/pull/12193) (5.2) | [11](11-compaction.md) |
| Naked pointers | not discussed | forbidden; no page table | [#10831](https://github.com/ocaml/ocaml/pull/10831) (5.0) | [2](02-values.md) |
| Statistical memory profiler | not discussed | removed in 5.0, restored per-domain and per-thread in 5.2–5.3 | [#12923](https://github.com/ocaml/ocaml/pull/12923) (5.3) | [9](09-weak-final-lazy.md) |
| Observability | not discussed | runtime events: per-domain ring buffers of GC phase and counter events | [#10964](https://github.com/ocaml/ocaml/pull/10964) (5.0) | [12](12-observing.md) |
| Custom blocks | not discussed | out-of-heap memory accelerates the major collector; dead young custom blocks are finalised by the minor collector | [#12318](https://github.com/ocaml/ocaml/pull/12318), [#12439](https://github.com/ocaml/ocaml/pull/12439) (5.1.1) | [9](09-weak-final-lazy.md) |

## 13.4 Timeline

The releases below name only the changes that altered the design or its
invariants. The `Changes` file has the full list.

**5.0 (December 2022).** The multicore runtime is merged
([#10831](https://github.com/ocaml/ocaml/pull/10831)): domains, effect handlers, the stop-the-world parallel
minor collector, the VCGC-style major collector, no naked pointers.
Runtime events replace the OCaml 4 eventlog ([#10964](https://github.com/ocaml/ocaml/pull/10964)). Compaction
and the statistical memory profiler are not available.

**5.1 (September 2023).** Major-GC work is accounted globally, so idle
domains no longer cause the collector to fall behind ([#11903](https://github.com/ocaml/ocaml/pull/11903)).
Major slices are decoupled from minor collections ([#11750](https://github.com/ocaml/ocaml/pull/11750)).
Mark-stack compression ([#11284](https://github.com/ocaml/ocaml/pull/11284)) and prefetching during marking
([#11827](https://github.com/ocaml/ocaml/pull/11827)) land. 5.1.1 changes the accounting of custom blocks and
finalises dead young custom blocks at minor collection ([#12318](https://github.com/ocaml/ocaml/pull/12318),
[#12439](https://github.com/ocaml/ocaml/pull/12439)).

**5.2 (May 2024).** Compaction returns ([#12193](https://github.com/ocaml/ocaml/pull/12193)). Size classes are
regenerated for cache-line-aligned atomics ([#12212](https://github.com/ocaml/ocaml/pull/12212)). The statistical
memory profiler is partly restored.

**5.3 (January 2025).** The maximum number of domains becomes a run-time
parameter ([#13272](https://github.com/ocaml/ocaml/pull/13272)). STW sections and barriers wait on futexes
instead of spinning ([#12579](https://github.com/ocaml/ocaml/pull/12579)). The statistical memory profiler is
fully restored ([#12923](https://github.com/ocaml/ocaml/pull/12923)). Syntax for effect handlers is added.

**5.4 (October 2025).** The minor collector can clear ephemerons whose
keys are dead ([#13643](https://github.com/ocaml/ocaml/pull/13643)). `Gc.ramp_up` is added ([#13300](https://github.com/ocaml/ocaml/pull/13300)). A
pacing bug after synchronous collections is fixed ([#13736](https://github.com/ocaml/ocaml/pull/13736)).

**5.5 (June 2026).** Mark delay: each cycle starts with a sweep-only
phase ([#13580](https://github.com/ocaml/ocaml/pull/13580)), and an idle phase delays marking on small heaps
([#14365](https://github.com/ocaml/ocaml/pull/14365)). The pool free-list representation changes ([#13616](https://github.com/ocaml/ocaml/pull/13616)).
Generational stack scanning arrives on ARM64, POWER and RISC-V
([#13594](https://github.com/ocaml/ocaml/pull/13594)). `Gc.Tweak` is added ([#14367](https://github.com/ocaml/ocaml/pull/14367)).

**5.5.1.** A bug-fix release. For the memory manager, it bounds the
per-domain cache of fiber stacks
([#14940](https://github.com/ocaml/ocaml/pull/14940)).

**5.6 (not yet released; this edition describes the 5.6 branch).**
Continuations shrink to one field
([#14469](https://github.com/ocaml/ocaml/pull/14469)). A group of ephemeron fixes and changes makes new rounds
wait for all domains ([#14774](https://github.com/ocaml/ocaml/pull/14774)) and guarantees that orphaned
ephemerons do not survive a cycle ([#14813](https://github.com/ocaml/ocaml/pull/14813)). A race in the marking of
lazy values is fixed ([#14816](https://github.com/ocaml/ocaml/pull/14816)). Prefetch instructions distinguish
reads from writes ([#14570](https://github.com/ocaml/ocaml/pull/14570)). Terminating domains no longer lose
their allocation statistics ([#15092](https://github.com/ocaml/ocaml/pull/15092)). On arm64, mutable stores use a
store-release by default ([#14922](https://github.com/ocaml/ocaml/pull/14922)), and `Atomic.fetch_and_add` is
compiled inline ([#14575](https://github.com/ocaml/ocaml/pull/14575)).

## 13.5 Reading the paper today

When reading the paper alongside the code, the following substitutions
bring it up to date:

- Read `gNumDomsToMark` as
  [`num_domains_to_mark`](sym:num_domains_to_mark). It can increase as
  well as decrease.
- Read Fig. 3's `cycleHeap` as
  [`stw_try_cycle_all_domains`](sym:stw_try_cycle_all_domains), followed
  by a sweep-only phase. The non-incremental root marking happens later,
  in [`caml_mark_roots_stw`](sym:caml_mark_roots_stw).
- Read Fig. 7's MARK phase as two phases, `Phase_sweep_and_mark_main` and
  `Phase_mark_final`, with the "finalise first" barrier between them made
  explicit.
- Read Fig. 7's `gEpheRound` and `gNumDomsMarkedEphe` as the fields of
  [`ephe_round_info`](sym:ephe_round_info). There, only the last domain to
  finish marking starts a new round.
- Read "Free" (blue) blocks as free runs with NOT_MARKABLE headers.
- Read the domain identifier stored in `Forcing` blocks, and
  `Lazy.try_force`, as gone.
