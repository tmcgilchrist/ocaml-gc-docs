# Glossary

Each entry links to the chapter that defines the term.

**adopt** — Take ownership of orphaned pools, ephemerons, finalisers or statistics of a terminated domain. ([Chapter 7](07-major-heap.md))

**allocation colour** — The colour given to a new major-heap block: UNMARKED before marking starts in a cycle, MARKED after. ([Chapter 8](08-major-gc.md))

**arena** — The committed part of a domain's minor heap reservation, `[young_start, young_end)`, in which it allocates. ([Chapter 4](04-allocation.md))

**backup thread** — A per-domain helper thread that answers STW interrupts while the domain's systhread is in a blocking section. ([Chapter 3](03-domains.md))

**block** — A header word followed by wosize fields; what a non-immediate value points to. ([Chapter 2](02-values.md))

**blocking section** — C code that has released the domain lock so that it can block without holding up the domain. ([Chapter 3](03-domains.md))

**cleaning** — Erasing an ephemeron's dead keys, and its data, once marking is final. ([Chapter 9](09-weak-final-lazy.md))

**colour** — The two header bits owned by the major collector: UNMARKED, MARKED, GARBAGE (rotating) or NOT_MARKABLE (fixed). ([Chapter 2](02-values.md))

**colour rotation** — The constant-time relabelling of the MARKED, UNMARKED and GARBAGE encodings at the end of each major cycle. ([Chapter 8](08-major-gc.md))

**compaction** — Moving live blocks out of sparsely used pools so the pools can be unmapped; explicit, via `Gc.compact`. ([Chapter 11](11-compaction.md))

**compressed stack** — The bitset into which small mark-stack entries are moved when the mark stack grows too large. ([Chapter 8](08-major-gc.md))

**continuation** — A heap object (`Cont_tag`) that owns a suspended fiber. ([Chapter 10](10-fibers.md))

**custom block** — A `Custom_tag` block with C operations, possibly a finaliser and out-of-heap resources. ([Chapter 9](09-weak-final-lazy.md))

**custom table** — A per-domain table of young custom blocks that have a finaliser or account out-of-heap memory. ([Chapter 6](06-minor-gc.md))

**darken** — Mark a block if it is UNMARKED and push its fields onto the mark stack. ([Chapter 8](08-major-gc.md))

**deletion barrier** — The part of the write barrier that darkens the value being overwritten while marking is in progress (Yuasa barrier). ([Chapter 5](05-write-barrier.md))

**direct allocation** — Allocation in the major heap that does not go through promotion (`caml_alloc_shr`). ([Chapter 4](04-allocation.md))

**domain** — A unit of parallelism: an OS thread running OCaml code, with its own minor heap, remembered sets, pools and mark stack. ([Chapter 3](03-domains.md))

**domain index** — A slot number in `[0, max_domains)`; reused after a domain terminates. ([Chapter 3](03-domains.md))

**domain lock** — The per-domain mutex held by whichever systhread is currently running OCaml code on that domain. ([Chapter 3](03-domains.md))

**end barrier** — The barrier at the end of a minor collection that separates promotion from the bookkeeping that follows it. ([Chapter 6](06-minor-gc.md))

**ephemeron** — A block with weak references to one or more keys and a data field that is reachable only if the ephemeron and all its keys are. ([Chapter 9](09-weak-final-lazy.md))

**fiber** — A small, growable stack, allocated outside the heap, on which an effect handler runs a computation. ([Chapter 10](10-fibers.md))

**finaliser** — A function registered with `Gc.finalise` or `Gc.finalise_last`, called when its value becomes unreachable. ([Chapter 9](09-weak-final-lazy.md))

**forwarding pointer** — Field 0 of a promoted or compacted block, holding the address of its new copy. ([Chapter 6](06-minor-gc.md))

**free run** — A sequence of consecutive free slots in a pool, headed by a NOT_MARKABLE `No_scan_tag` header whose wosize is the run length. ([Chapter 7](07-major-heap.md))

**GARBAGE** — The colour of blocks found unreachable by the previous cycle; freed by sweeping. ([Chapter 8](08-major-gc.md))

**global roots** — Roots that any domain can change: registered C global roots and module data. ([Chapter 8](08-major-gc.md))

**half-arena trigger** — `young_trigger` at the middle of a domain's arena; crossing it schedules a major slice. ([Chapter 4](04-allocation.md))

**header** — The word before a block holding its wosize, colour and tag (and optional reserved bits). ([Chapter 2](02-values.md))

**idle sub-state** — Slices after sweeping has finished in which no marking is done until enough work credit has accrued. ([Chapter 8](08-major-gc.md))

**immediate** — A value whose least significant bit is 1: a tagged integer, never followed by the collector. ([Chapter 2](02-values.md))

**interrupt** — A request to another domain, delivered by setting its `young_limit` so that its next allocation or poll enters the runtime. ([Chapter 3](03-domains.md))

**large allocation** — A major-heap block of more than 128 words including the header, obtained from `malloc`. ([Chapter 7](07-major-heap.md))

**leader** — The domain that starts an STW section. ([Chapter 3](03-domains.md))

**local roots** — Roots that only their own domain changes: stacks, registers, C locals, systhread state. ([Chapter 8](08-major-gc.md))

**major cycle** — One complete pass of the major collector, from one colour rotation to the next. ([Chapter 8](08-major-gc.md))

**major heap** — The shared heap of promoted and directly allocated blocks, managed by the major collector. ([Chapter 7](07-major-heap.md))

**mark delay** — Starting each major cycle with a sweep-only phase; marking begins at a later minor collection. ([Chapter 8](08-major-gc.md))

**mark stack** — A domain's private stack of field ranges still to be scanned; it stands in for a grey colour. ([Chapter 8](08-major-gc.md))

**MARKED** — The colour of blocks shown reachable in the current cycle, or allocated after marking started. ([Chapter 8](08-major-gc.md))

**minor collection** — An STW section in which every domain promotes the live objects of its minor heap. ([Chapter 6](06-minor-gc.md))

**minor heap** — A domain's small region for new objects, allocated by bumping a pointer downwards. ([Chapter 4](04-allocation.md))

**mopup** — Draining a domain's todo list during a minor collection: promoting what the fields of promoted blocks point to. ([Chapter 6](06-minor-gc.md))

**mutator** — The OCaml program, as distinct from the collector. ([Chapter 1](01-overview.md))

**naked pointer** — A pointer-like word to memory without a valid OCaml header; forbidden in OCaml 5. ([Chapter 2](02-values.md))

**NOT_MARKABLE** — The fixed fourth colour, for static and out-of-heap blocks, free pool slots and the continuation scan lock. ([Chapter 2](02-values.md))

**orphaned** — Belonging to a terminated domain and held on global lists until adopted. ([Chapter 7](07-major-heap.md))

**pacing** — Deciding how much collection work each slice does, so that the major cycle keeps pace with allocation. ([Chapter 8](08-major-gc.md))

**phase** — One of the four stages of a major cycle: `Phase_sweep_main`, `Phase_sweep_and_mark_main`, `Phase_mark_final`, `Phase_sweep_ephe`. ([Chapter 8](08-major-gc.md))

**poll** — A comparison of the allocation pointer against `young_limit`, inserted by the compiler where no allocation would otherwise occur. ([Chapter 4](04-allocation.md))

**pool** — A 4096-word region of the major heap, owned by one domain and divided into equal slots of one size class. ([Chapter 7](07-major-heap.md))

**promotion** — Copying a live young block into the major heap during a minor collection. ([Chapter 6](06-minor-gc.md))

**remembered set** — The per-domain tables of major-heap fields that may point into a minor heap (`major_ref`, `ephe_ref`, `custom`). ([Chapter 5](05-write-barrier.md))

**root** — A location outside the heap being collected from which objects in it can be reached. ([Chapter 1](01-overview.md))

**round** — One global pass of ephemeron marking (an *ephemeron cycle* in the code); a new one starts whenever a domain empties its mark stack. ([Chapter 9](09-weak-final-lazy.md))

**safepoint** — An allocation or poll at which a domain may enter the runtime and take part in a collection. ([Chapter 4](04-allocation.md))

**short-circuit** — Replace a pointer to a `Forward_tag` block by its field 0. ([Chapter 9](09-weak-final-lazy.md))

**size class** — One of the 32 slot sizes into which pools are divided. ([Chapter 7](07-major-heap.md))

**slice** — A short burst of major-collector work, interleaved with the mutator on each domain. ([Chapter 8](08-major-gc.md))

**slot** — One fixed-size cell of a pool. ([Chapter 7](07-major-heap.md))

**snapshot-at-the-beginning** — The guarantee that every object reachable when marking starts is marked in that cycle. ([Chapter 5](05-write-barrier.md))

**stack cache** — Per-domain free lists of fiber stacks in a few size classes. ([Chapter 10](10-fibers.md))

**statmemprof** — The sampling allocation profiler (`Gc.Memprof`); it holds sampled blocks weakly. ([Chapter 9](09-weak-final-lazy.md))

**STW section** — A stop-the-world section: a function run on all domains at once, between barriers, while no mutator runs. ([Chapter 3](03-domains.md))

**sweeping** — Turning GARBAGE blocks back into free slots (or freeing large allocations). ([Chapter 7](07-major-heap.md))

**systhread** — A thread of the `Thread` library; several may share a domain, one at a time. ([Chapter 3](03-domains.md))

**tag** — The 8-bit header field that says how to interpret a block's contents. ([Chapter 2](02-values.md))

**todo list** — In the minor collector, the list of promoted blocks whose fields remain to be scanned; in ephemeron marking, the ephemerons not yet decided this cycle. ([Chapter 6](06-minor-gc.md))

**UNMARKED** — The colour of blocks not yet shown reachable in the current cycle. ([Chapter 8](08-major-gc.md))

**value** — A machine word: either an immediate or a pointer to a block. ([Chapter 2](02-values.md))

**whsize** — A block's size in words including the header. ([Chapter 2](02-values.md))

**work counter** — The global count of collection work done in the current cycle, compared against the allocation counter to pace slices. ([Chapter 8](08-major-gc.md))

**wosize** — A block's size in words, excluding the header. ([Chapter 2](02-values.md))

**write barrier** — The code run on every store to a mutable field: remembered-set update plus deletion barrier. ([Chapter 5](05-write-barrier.md))

**young** — Pointing into some domain's minor heap (`Is_young`). ([Chapter 2](02-values.md))
