# 1. Overview

OCaml 5 manages memory with a generational collector shared by all
domains (parallel threads of OCaml execution). New objects are allocated
by bumping a pointer in a small, domain-local **minor heap**. A parallel,
stop-the-world copying collector empties the minor heap into a large
shared **major heap**. A mark-and-sweep collector manages the major heap.
It is mostly concurrent and incremental, never moves objects, and runs in
small slices interleaved with the program on every domain. This chapter
defines the vocabulary used in the rest of the book and gives a summary
of each subsystem, with a pointer to the chapter that covers it.

## 1.1 Origins

Until OCaml 4.14 the runtime was single-threaded: one heap, one
collector, one mutator. OCaml 5.0 (December 2022) merged the *Multicore
OCaml* runtime ([#10831](https://github.com/ocaml/ocaml/pull/10831)),
described in the ICFP 2020 paper [*Retrofitting Parallelism onto OCaml*](https://doi.org/10.1145/3408995).
The paper set two requirements that still drive the design. First,
sequential programs must keep their performance and their GC pause times.
Second, the C foreign-function interface, which reads OCaml memory with
plain loads, must keep working.

The paper presents one major collector and two minor collectors. The
concurrent minor collector gives each domain a private minor heap and
uses a read barrier to promote objects that another domain reaches. It
was abandoned: reads of mutable fields, including those in C code, would
have needed a barrier that could also be a safepoint, and the
measurements showed the alternative faster in almost all cases anyway. The design
that shipped is the paper's §4.4 *stop-the-world parallel* minor
collector. Pointers from one domain's minor heap into another's are
allowed, and every minor collection empties all minor heaps at once.
[Chapter 13](13-paper.md) traces what changed after the paper.

## 1.2 Values and blocks

A **value** is one machine word. If its least significant bit is 1 it is
an **immediate**, a 63-bit (or 31-bit) integer the collector ignores.
Otherwise it is a pointer to a **block**: a sequence of words preceded by
a one-word **header** that holds the block's size in words (its
**wosize**), an 8-bit **tag** describing the contents, and two bits of
**colour** used by the major collector. Blocks whose tag is below
`No_scan_tag` contain values that the collector must trace. Blocks with
higher tags (strings, floats, custom blocks) contain raw data.
[Chapter 2](02-values.md) gives the details.

OCaml 5 has no **naked pointers**. A naked pointer is a word that looks
like a pointer, because its low bit is 0, but points outside the heap at
memory with no valid header. OCaml 4 could tell heap addresses apart with
a page table. OCaml 5 has none, because maintaining one would need
synchronisation between domains. Every pointer the collector can see must
therefore point either into the heap or at something with a valid header
that it is told not to mark.

## 1.3 Domains and the mutator

The **mutator** is the OCaml program, as distinct from the collector.
Following the paper, the book uses this term even though OCaml programs
mutate little.

A **domain** is a unit of parallelism: an OS thread that runs OCaml code
together with the runtime state it needs to do so without
synchronisation. That state includes the domain's minor heap, its
remembered sets, its share of the major heap, its mark stack and its
fiber stacks. It lives in a structure that C code reaches through
`Caml_state` and that native code keeps in a dedicated register
([`caml_domain_state`](sym:runtime/caml/domain_state.h:caml_domain_state),
generated from [`domain_state.tbl`](src:runtime/caml/domain_state.tbl)).
The number of domains is limited by a run-time parameter (default 128 on
64-bit systems).

A **systhread** is a thread of the `Thread` library. Several systhreads
may share a domain, but only the one holding the domain's **domain lock**
runs OCaml code. While a systhread waits in a **blocking section**
(typically a system call), it releases the lock. During that time a
per-domain **backup thread** answers the collector's requests on the
domain's behalf. See [Chapter 3](03-domains.md).

## 1.4 Safepoints, interrupts and stop-the-world sections

Some collector operations need every domain to stop at a known state. A
**stop-the-world (STW) section** runs a function on all domains at once,
between barriers, while no mutator runs. Minor collections and the
transitions of the major collector are STW sections.

To start one, a domain **interrupts** the others: it sets their
`young_limit` field to the maximum address. Each domain compares its
allocation pointer against `young_limit` whenever it allocates, so the
next allocation fails and enters the runtime, which notices the request.
Code that does not allocate would never notice. The compiler therefore
inserts **polls** at loop back-edges and function entries that need
them. A poll is a comparison against `young_limit` that allocates
nothing. A **safepoint** is any allocation or poll at which a domain may
enter the runtime and take part in collection. Interrupts and STW
sections are in [Chapter 3](03-domains.md); allocation and polling are in
[Chapter 4](04-allocation.md).

## 1.5 The minor heap

All minor heaps lie in one contiguous range of reserved virtual memory.
Each domain allocates downwards in its own **arena** of that range by
decrementing an allocation pointer, `young_ptr`. Testing whether a
value is in some minor heap is therefore a single range comparison,
[`Is_young`](sym:Is_young). Blocks larger than
[`Max_young_wosize`](sym:Max_young_wosize) (256 words) are allocated
directly in the major heap.

A **minor collection** (minor GC) starts when any domain fills its arena.
It is an STW section in which every domain **promotes** the live objects
of its own minor heap: it copies them into the major heap and leaves a
forwarding pointer behind. The **roots** of a minor collection are the
places outside the minor heap from which young objects can be reached:

- the stacks and registers of every fiber running on the domain;
- local roots registered by C code (`CAMLparam`, `CAMLlocal`);
- global roots registered with the runtime;
- the **remembered set**, which records every major-heap field that may
  point into a minor heap.

Two domains may try to promote the same object. They race to install a
forwarding header with a compare-and-swap, and the loser follows the
winner's forwarding pointer. Once every domain has finished, all minor
heaps are empty and the mutators resume. See [Chapter 6](06-minor-gc.md).

## 1.6 The write barrier

Mutable fields are written through the **write barrier**,
[`caml_modify`](sym:caml_modify) (or the code the compiler emits for it).
The barrier does two jobs:

1. **Generational.** If a major-heap field is made to point at a young
   value, the field's address goes into the domain's remembered set, so
   the next minor collection can update it.
2. **Concurrent marking.** While the major collector is marking, the
   *old* value of the field is **darkened**: marked and pushed onto the
   domain's mark stack. This is a **deletion barrier** (also called a
   [Yuasa barrier](https://doi.org/10.1016/0164-1212(90)90084-Y)). It guarantees **snapshot-at-the-beginning**: every
   object reachable when marking started will be marked in this cycle,
   whatever the mutator does in the meantime. The collector therefore
   never needs to rescan the heap, and the amount of marking work in a
   cycle is bounded.

Initialising stores into freshly allocated blocks, and all reads, need no
barrier. This is what keeps the C API unchanged from OCaml 4. See
[Chapter 5](05-write-barrier.md).

## 1.7 The major heap

The major heap is shared: any domain may read or point to any object in
it. Allocation in it is nevertheless domain-local, in the style of the
[Streamflow](https://doi.org/10.1145/1133956.1133968) allocator. Each domain owns a set of **pools**, 4096-word
regions. Each pool is carved into equal slots of one **size
class**. There are 32 size classes, covering blocks of up to 128 words
including the header. Larger blocks are **large allocations**, obtained
from `malloc` and kept on a per-domain list.

Because a domain allocates only into its own pools, and only the owner
sweeps a pool, major allocation needs no locks in the common case. When a
domain terminates, its pools are **orphaned** and later adopted by
another domain. See [Chapter 7](07-major-heap.md).

## 1.8 The major collector

The major collector traces the heap from the roots and frees what it did
not reach. It works in **major cycles**. Each cycle has two activities:

- **Marking** finds reachable objects. Each domain has a **mark stack**
  of objects that have been marked but whose fields have not yet been
  scanned. Marking is *idempotent*: two domains may mark the same object,
  which wastes some work but is harmless. No domain locks anything.
- **Sweeping** frees unreachable objects. Each domain sweeps only the
  pools and large allocations it owns, so sweeping needs no
  synchronisation either.

Instead of a mark bit that is cleared after each cycle, every block has
one of three rotating **colours**: UNMARKED, MARKED and GARBAGE. A fourth
colour, NOT_MARKABLE, marks blocks the collector must ignore. Marking
turns UNMARKED blocks into MARKED ones. Sweeping frees GARBAGE blocks. At
the end of each cycle, with all domains stopped, the meaning of the
colour encodings rotates:

```text
          colour encoding held by an object
          A          B          C
cycle n   MARKED     UNMARKED   GARBAGE      (marking turns B into A)
cycle n+1 UNMARKED   GARBAGE    MARKED       (survivors A become UNMARKED,
                                              unreached B become GARBAGE)
```

Because marking and sweeping act on disjoint sets of colours, they can
run at the same time, even on the same domain. This idea comes from the
[Very Concurrent Garbage Collector](https://doi.org/10.1145/286860.286878) (VCGC) design that the paper adopts.

Work happens in **slices**: short bursts of marking and sweeping that a
domain performs when its allocation says it owes some work. Two global
counters, one for allocation and one for collection work, decide how
much each slice should do so that the cycle keeps pace with allocation
across all domains.

A cycle passes through four **phases**. Each transition happens in an
STW section, once global counters show that all domains have finished
the work the current phase requires.

```text
Phase_sweep_main           sweep only; new blocks are allocated UNMARKED
      │
      ▼  (roots marked during a minor collection)
Phase_sweep_and_mark_main  sweep and mark; new blocks are allocated MARKED
      │
      ▼
Phase_mark_final           find Gc.finalise values; finish marking
      │
      ▼
Phase_sweep_ephe           clean ephemerons; find Gc.finalise_last values
      │
      ▼  (colours rotate in an STW section)
next cycle's Phase_sweep_main
```

The first phase, in which nothing is marked, is the **mark delay** added
in OCaml 5.5 ([#13580](https://github.com/ocaml/ocaml/pull/13580)). The
paper starts marking immediately after the colour rotation. Delaying it
lets objects that die soon after the cycle starts be freed in the same
cycle. See [Chapter 8](08-major-gc.md).

## 1.9 Objects with special treatment

A few kinds of object interact with the collector beyond "trace the
fields":

- An **ephemeron** ([Hayes 1997](https://doi.org/10.1145/263698.263733)) holds weak references to one or more keys and a data
  field. The data is reachable only if the ephemeron and all its keys are
  reachable by other paths. Weak arrays are ephemerons without data.
  Ephemerons need extra marking rounds, coordinated across domains, and a
  cleaning pass at the end of marking.
- A **finaliser** is a function registered with `Gc.finalise` or
  `Gc.finalise_last`, called when its value becomes unreachable.
- **Lazy values** change tag when forced, which races with the marker.
  The mutator and the marking loop both use compare-and-swap on the
  header.
- **Custom blocks** may carry C finalisers, and they report out-of-heap
  memory that speeds up the collector.

See [Chapter 9](09-weak-final-lazy.md).

## 1.10 Fibers

Effect handlers run computations on **fibers**: small, growable stacks
that the runtime allocates outside the heap. A **continuation** is a heap
object that owns a suspended fiber. Fiber stacks contain values and must
be scanned. Under snapshot-at-the-beginning, a suspended stack must be
scanned before the mutator resumes it. The mutator and a marking domain
may race to do this; a compare-and-swap on the continuation's header
decides which one scans. See [Chapter 10](10-fibers.md).

## 1.11 What is shared and what is local

Most of the design's performance comes from keeping state domain-local.
The table lists the main pieces of state and how they are shared.

| State | Ownership | Synchronisation |
|---|---|---|
| minor heap arena, `young_ptr` | domain | none; other domains only read objects in it |
| remembered sets | domain | none during the mutator; read by all in the minor STW section |
| pools, large allocations | domain (until orphaned) | none for allocation and sweeping; orphan lists under a mutex |
| object colours | shared | relaxed atomic header loads and stores; CAS for continuations and lazy values |
| mark stack | domain | none |
| colour encodings (`caml_global_heap_state`), GC phase | global | written only inside STW sections |
| GC work counters, termination counters | global | atomics |
| ephemeron and finaliser lists | domain (until orphaned) | counters and STW sections |

## 1.12 Map of the source

| File | Role | Chapter |
|---|---|---|
| [`runtime/domain.c`](src:runtime/domain.c) | domains, STW sections, interrupts, minor heap reservation | [3](03-domains.md), [4](04-allocation.md) |
| [`runtime/memory.c`](src:runtime/memory.c), [`runtime/caml/memory.h`](src:runtime/caml/memory.h) | write barrier, allocation from C, memory-model Notes | [4](04-allocation.md), [5](05-write-barrier.md) |
| [`runtime/minor_gc.c`](src:runtime/minor_gc.c) | minor collection, promotion, remembered sets | [6](06-minor-gc.md) |
| [`runtime/shared_heap.c`](src:runtime/shared_heap.c) | pools, large allocations, sweeping, colour rotation, compaction | [7](07-major-heap.md), [11](11-compaction.md) |
| [`runtime/major_gc.c`](src:runtime/major_gc.c) | phases, marking, pacing, ephemeron marking, end of cycle | [8](08-major-gc.md), [9](09-weak-final-lazy.md) |
| [`runtime/weak.c`](src:runtime/weak.c), [`runtime/finalise.c`](src:runtime/finalise.c) | ephemeron primitives, finalisers | [9](09-weak-final-lazy.md) |
| [`runtime/fiber.c`](src:runtime/fiber.c) | fiber stacks, continuations | [10](10-fibers.md) |
| [`runtime/roots.c`](src:runtime/roots.c), [`runtime/globroots.c`](src:runtime/globroots.c) | local and global roots | [6](06-minor-gc.md), [8](08-major-gc.md) |
| [`runtime/gc_ctrl.c`](src:runtime/gc_ctrl.c), [`runtime/gc_stats.c`](src:runtime/gc_stats.c), [`runtime/runtime_events.c`](src:runtime/runtime_events.c) | parameters, statistics, tracing | [12](12-observing.md) |
| [`asmcomp/polling.ml`](src:asmcomp/polling.ml) | insertion of polls by the native compiler | [4](04-allocation.md) |

The Note that serves as an entry point to the source is Note [Major GC
overview] at the top of `major_gc.c`. It summarises the design and
lists every other Note.
