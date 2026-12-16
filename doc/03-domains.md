# 3. Domains and stop-the-world sections

A domain is the unit of parallelism in OCaml 5: an OS thread that runs OCaml code, with its own minor heap, its own share of the major heap and its own bookkeeping, all reached through one per-domain structure. Most of the time domains run independently. When the runtime needs every domain to agree on something (a minor collection, a major GC phase change, a resize of the minor heap reservation) it runs a **stop-the-world section**: every domain is interrupted and runs the same callback, synchronising through barriers. This chapter describes what a domain owns, how domains are created and terminated, how one domain interrupts another, and the stop-the-world protocol itself. Two ideas carry most of the weight. First, a single global request record serves every section, and it is safe to reuse only because the *last* domain to leave a section, not the one that started it, ends it. Second, every domain must always be able to answer an interrupt, even when its thread is blocked in a system call; a per-domain backup thread takes over that duty.

**Source files:** [`runtime/domain.c`](src:runtime/domain.c), [`runtime/caml/domain.h`](src:runtime/caml/domain.h), [`runtime/caml/domain_state.tbl`](src:runtime/caml/domain_state.tbl), [`runtime/caml/domain_state.h`](src:runtime/caml/domain_state.h), [`runtime/platform.c`](src:runtime/platform.c), [`runtime/caml/platform.h`](src:runtime/caml/platform.h), [`runtime/signals.c`](src:runtime/signals.c), [`otherlibs/systhreads/st_stubs.c`](src:otherlibs/systhreads/st_stubs.c), [`otherlibs/systhreads/st_pthreads.h`](src:otherlibs/systhreads/st_pthreads.h).

## What a domain owns

Each domain has two records.

- A [`caml_domain_state`](sym:caml_domain_state), reached through `Caml_state`. It holds everything the mutator and the collector touch on the fast path: the minor heap pointers, the current fiber stack, the exception handler, the mark stack, the domain's pool allocator state ([`shared_heap`](sym:shared_heap)), its ephemeron and finaliser bookkeeping, its allocation counters, pending-request flags and statistics.
- A [`dom_internal`](sym:dom_internal), private to [`runtime/domain.c`](src:runtime/domain.c). It holds what other domains need in order to talk to this one: the **interruptor** (the fields used to deliver interrupts, described below), the **domain lock**, the backup thread's mailbox, and the bounds of the domain's slice of the minor heap reservation.

All `dom_internal` records live in one array, [`all_domains`](sym:all_domains), allocated by [`caml_init_domains`](sym:caml_init_domains) for the maximum number of domains and never moved. A `caml_domain_state` is allocated the first time its slot is used and is reused by later domains in the same slot; it is never freed.

A domain owns, in the sense of being the only one allowed to touch them without synchronisation: its minor heap **arena** (the committed part of its slice of the minor heap reservation; see [Chapter 4](04-allocation.md)), its pools and large allocations in the major heap ([Chapter 7](07-major-heap.md)), its mark stack, and its remembered set. What it owns, it must give away when it terminates (see [Terminating a domain](#terminating-a-domain)).

## `Caml_state` and `domain_state.tbl`

The layout of `caml_domain_state` is written once, in [`runtime/caml/domain_state.tbl`](src:runtime/caml/domain_state.tbl), as a list of `DOMAIN_STATE(type, name)` entries. Three consumers expand it with different definitions of the macro:

- **C.** [`runtime/caml/domain_state.h`](src:runtime/caml/domain_state.h) turns each entry into a field `CAMLalign(8) type name;` and counts the fields in `Domain_state_num_fields`. A `static_assert` in [`runtime/domain.c`](src:runtime/domain.c#text=Check that the domain_state structure was laid out without padding) checks that the structure has no padding, so field *i* is at byte offset 8*i*.
- **Assembly.** Each `runtime/<arch>.S` includes the same file to define `domain_field_caml_<name>` as the field index, and a macro `Caml_state(var)` that addresses `8*index` off the reserved register.
- **The compiler.** [`utils/domainstate.ml.c`](src:utils/domainstate.ml.c) is preprocessed from the same table into a variant type with one constructor per field and an `idx_of_field` function; the code emitters use it to address fields off the reserved register.

Native code keeps a pointer to the current domain's state in a reserved register, so an allocation or a poll is one compare against memory, with no thread-local lookup:

| Architecture | Register | Where stated |
|---|---|---|
| amd64 | `r14` | [`asmcomp/amd64/proc.ml`](src:asmcomp/amd64/proc.ml#text=r14         domain state pointer) |
| arm64 | `x28` | [`asmcomp/arm64/proc.ml`](src:asmcomp/arm64/proc.ml#text=domain state pointer) |
| POWER | `r30` | [`asmcomp/power/proc.ml`](src:asmcomp/power/proc.ml#text=domain state pointer) |
| RISC-V | `s11` | [`asmcomp/riscv/proc.ml`](src:asmcomp/riscv/proc.ml#text=domain pointer (preserved by C)) |
| s390x | `r10` | [`asmcomp/s390x/proc.ml`](src:asmcomp/s390x/proc.ml#text=domain state pointer (preserved by C)) |

The register is loaded from the first C argument when C enters OCaml: `caml_start_program` and the `caml_callback*` assembly stubs receive `Caml_state` from C (for example `res = caml_start_program(Caml_state);` in [`runtime/startup_nat.c`](src:runtime/startup_nat.c)). On the C side, [`caml_state`](sym:caml_state) is a thread-local variable; `Caml_state` reads it and, in debug builds, asserts that it is not `NULL`. Where thread-local variables cannot be shared across DLLs, C code calls the getter [`caml_get_domain_state`](sym:caml_get_domain_state) instead.

The last field, `extra_params`, is an array of 64 words used to pass function arguments that do not fit in registers. It must stay last because it is not a scalar. This is also why `max_arguments_for_tailcalls` in each `proc.ml` is the number of argument registers plus 64.

A thread that does not hold the domain lock has no business touching the domain's state, and the runtime enforces this cheaply: [`caml_release_domain_lock`](sym:caml_release_domain_lock) sets `caml_state` to `NULL`, and [`caml_acquire_domain_lock`](sym:caml_acquire_domain_lock) restores it. Inside a blocking section, `Caml_state` is therefore `NULL` on that thread.

## Indices, unique ids and the maximum number of domains

A domain has two identities.

- Its **domain index** is the position of its slot in `all_domains`, in `[0, max_domains)`. It is stored in `dom_internal.id` and `Caml_state->id`, returned by [`caml_domain_index`](sym:caml_domain_index) and exposed as `Domain.self_index` ([`caml_ml_domain_index`](sym:caml_ml_domain_index), [#13171](https://github.com/ocaml/ocaml/pull/13171)). The index of a terminated domain may be given to a new domain. Everything sized "per domain" is indexed by it: the minor heap reservation, the sampled GC statistics, the runtime-events rings and the systhreads thread table.
- Its **unique id** is never reused (except after wrap-around on 32-bit platforms, and even then 0 is never reused). It comes from [`fresh_domain_unique_id`](sym:fresh_domain_unique_id), a counter protected by `all_domains_lock`; the main domain gets 0. It is exposed as `Domain.self` ([`caml_ml_domain_id`](sym:caml_ml_domain_id)). [`caml_find_index_of_running_domain`](sym:caml_find_index_of_running_domain) maps a unique id back to an index.

The maximum number of domains is a runtime parameter, `d` in `OCAMLRUNPARAM` (`params->max_domains`, parsed in [`runtime/startup_aux.c`](src:runtime/startup_aux.c)). It defaults to [`Max_domains_def`](sym:Max_domains_def) (128 on 64-bit platforms, 16 on 32-bit) and must lie between 1 and [`Max_domains_max`](sym:Max_domains_max) (4096). It cannot change after startup, because it sizes `all_domains`, every other per-index array, and the minor heap reservation (one slice per index).

### Active, parked and stopped slots

[`stw_domains`](sym:stw_domains) is a permutation of pointers into `all_domains`, protected by `all_domains_lock` and split into three contiguous regions:

```text
 stw_domains.domains
 [0 ....... active_domains) [active ...... parked_domains) [parked ..... max_domains)
  active: STW participants   parked: being created          stopped: unused
```

An **STW participant** is a domain in the active region. [`park_next_stopped_domain`](sym:park_next_stopped_domain), [`activate_parked_domain`](sym:activate_parked_domain), [`stop_parked_domain`](sym:stop_parked_domain) and [`stop_active_domain`](sym:stop_active_domain) move a slot between regions by swapping entries at the region boundaries. A newly stopped slot is swapped to the front of the stopped region, so it is the next one to be parked; slots never used stay at the tail in index order. Consequently the slots that have ever been used form a prefix of `all_domains`. [`caml_interrupt_all_signal_safe`](sym:caml_interrupt_all_signal_safe) and `caml_find_index_of_running_domain` rely on this: they scan `all_domains` without a lock and stop at the first slot whose interrupt word was never published. The debug-only [`check_stw_domains`](sym:check_stw_domains) asserts the prefix property. The parked region was added by [#14161](https://github.com/ocaml/ocaml/pull/14161) (OCaml 5.5) so that a slot can be reserved during the fallible initialisation of a domain without making it a participant.

## Creating a domain

`Domain.spawn` calls [`caml_domain_spawn`](sym:caml_domain_spawn) on the parent. The parent refuses if the program is shutting down (`domains_exiting`, set when `caml_shutdown` stops the domains that are still running), installs its own backup thread if it has none yet (domain 0 runs without one until its first spawn), roots the closure, and creates an OS thread running [`domain_thread_func`](sym:domain_thread_func). That thread calls [`domain_create`](sym:domain_create), which does the real work on the new domain's own thread:

1. Take `all_domains_lock` and wait until no STW section is running (`stw_leader == 0`), waiting on `all_domains_cond`, which the end of every section broadcasts.
2. Park the next stopped slot, allocate or reuse its `caml_domain_state`, and take that slot's domain lock.
3. Increment [`caml_num_domains_running`](sym:caml_num_domains_running) immediately, so that [`caml_domain_alone`](sym:caml_domain_alone) is never wrongly true while the new domain may run.
4. Publish the interrupt word (a pointer to the new domain's `young_limit`) with a release store, after initialising `young_limit`, so that a signal handler never writes through it into an uninitialised domain.
5. Set up memprof, the remembered set, the pool allocator, the major GC state, the minor heap arena (always of the startup size `params->init_minor_heap_wsz`, not the parent's current size), domain-local storage, the stack cache and the main fiber stack. Each step has an unwinding path. Once nothing can fail, assign the unique id.
6. Mark the interruptor running and move the slot from parked to active, then release `all_domains_lock`.

Because the domain holds `all_domains_lock` from step 1 to step 6 and starts only when there is no leader, **domain initialisation never overlaps an STW section**: no section can observe a half-initialised participant. The comment in `unreserve_minor_heaps_reservation_from_stw_single` relies on exactly this.

Waiting in step 1 could starve: STW sections start and end continuously (every minor collection is one), and the creating thread may lose the race for the lock every time. So `domain_create` waits passively for at most one section. The next time it finds a leader, it increments `stw_requests_suspended`, waits for that section to end, decrements the counter and broadcasts `requests_suspended_cond`. While the counter is non-zero, any would-be leader that wins the lock waits on `requests_suspended_cond` instead of starting a section ([#12579](https://github.com/ocaml/ocaml/pull/12579)). That waiter does not serve interrupts while it waits, which is safe: it saw no leader under the lock, and nobody can become leader until the counter is back to zero.

Meanwhile the parent waits for the child's handshake. It must keep serving STW interrupts while it waits: the child may be waiting for a section to end, and that section may be waiting for the parent. The parent waits on its own `interruptor.cond`, which is broadcast both by the child's handshake ([`handshake_success`](sym:handshake_success), [`handshake_failure`](sym:handshake_failure)) and by [`caml_send_interrupt`](sym:caml_send_interrupt), so one wait covers both events; on wake-up it serves any pending interrupt before waiting again.

After the handshake, the child installs its backup thread, emits `EV_DOMAIN_SPAWN`, runs the systhreads initialisation hook and calls the closure. When the closure returns, [`sync_and_terminate`](sym:sync_and_terminate) stores the result for `Domain.join` and calls `caml_domain_terminate(false)`.

## Terminating a domain

[`caml_domain_terminate`](sym:caml_domain_terminate) is the delicate one. A terminating domain must give away its minor heap contents, its unfinished marking and sweeping, its ephemerons and finalisers, its pools and its statistics, and it must leave the participant set only when no STW section is counting on it. The order is fixed by Note [Domain termination]; in short:

1. Set `terminating`, join the domain's other systhreads and run the termination hooks. No OCaml code runs on the domain afterwards.
2. Loop: finish sweeping, empty the minor heap (this also serves a section that has already interrupted the domain), finish marking, orphan ephemerons and finalisers. Orphaning can create new work, so repeat until both marking and sweeping are done. Then orphan the pools, which is valid only on a fully swept heap ([#14025](https://github.com/ocaml/ocaml/pull/14025)).
3. Take `all_domains_lock`. If an STW interrupt is pending, a leader has counted this domain: release the lock and go round the loop again, taking part in that section. Otherwise leave the participant set, free the minor heap arena and emit `EV_DOMAIN_TERMINATE`, all before releasing the lock.
4. Tear down the remaining state, holding the domain lock so that a new domain cannot start using the reused `caml_domain_state` yet. The allocation statistics are not handed over: they stay in the `caml_domain_state`, for the next domain in the slot (see [Chapter 12](12-observing.md#live-sampled-and-orphaned-statistics)).
5. Stop the backup thread, release the domain lock, and decrement `caml_num_domains_running` last of all.

Step 3 is where "is my interrupt pending?" becomes the right question: a leader counts participants and sets their pending flags under the same lock (see [Becoming the leader](#becoming-the-leader-what-try-means)). The reason for step 5's ordering is given in the comment "Note: [caml_domain_spawn] and [caml_domain_alone()]" above `caml_domain_spawn`: fast paths guarded by `caml_domain_alone()` (in the pool allocator and the minor collector, for example) assume that no other domain's runtime code can be running, so the count may only drop once cleanup is finished.

The main domain terminates with `last` set, from [`caml_shutdown`](sym:caml_shutdown), and only when it is alone. If other domains are still running, `caml_shutdown` calls [`caml_stop_all_domains`](sym:caml_stop_all_domains) instead, which sets `domains_exiting` and runs an STW section, [`stw_terminate_domain`](sym:stw_terminate_domain), in which every other domain's thread exits (or, if the domain is answering through its backup thread, is cancelled) without any cleanup. With `last` set, the domain finishes the whole major cycle itself, never leaves the participant set, adopts every orphaned pool and finalises the remaining heap.

## The domain lock and systhreads

The **domain lock** (`dom_internal.domain_lock`) is held by whichever OS thread is currently acting as the domain. Holding it entitles a thread to use the domain's `caml_domain_state`, to run OCaml code or runtime code on the domain's behalf, and to serve the domain's STW interrupts. The domain's thread takes it in `domain_create` and releases it at the end of `caml_domain_terminate`.

Systhreads (the `Thread` library) multiplex several OS threads onto one domain. Each domain has a master lock ([`st_masterlock`](sym:st_masterlock)) that arbitrates among the domain's threads; the thread that wins it then takes the domain lock ([`st_masterlock_acquire`](sym:st_masterlock_acquire) calls `st_bt_lock_acquire`). Preemption is cooperative: a per-domain tick thread ([`caml_thread_tick`](sym:caml_thread_tick)) sets `requested_external_interrupt` and calls `caml_interrupt_self` every 50 ms, and the running thread yields at its next poll, as a delayable pending action ([#12882](https://github.com/ocaml/ocaml/pull/12882)). The tick thread is a different OS thread from the one it interrupts, which is allowed: any thread may set `young_limit` to the interrupt value.

A **blocking section** is a region of C code, bracketed by [`caml_enter_blocking_section`](sym:caml_enter_blocking_section) and [`caml_leave_blocking_section`](sym:caml_leave_blocking_section), in which a thread has released the domain lock so that it can block (in a system call, on a mutex, in `Condition.wait`) without holding up the domain. Without systhreads the hooks are [`caml_enter_blocking_section_default`](sym:caml_enter_blocking_section_default) and [`caml_leave_blocking_section_default`](sym:caml_leave_blocking_section_default): tell the backup thread, then release the lock; on the way back, tell the backup thread, then reacquire the lock. `caml_enter_blocking_section` first serves any GC interrupt and runs pending signal handlers, and after releasing the lock it re-reads `young_limit`: if an interrupt arrived in between, it takes the lock back, processes it and tries again.

The domain lock is an ordinary mutex, and the runtime must not block on another mutex while holding it if that could deadlock with an STW section. The rule is spelled out in the "Warning: blocking functions" comment in [`runtime/caml/platform.h`](src:runtime/caml/platform.h#text=Warning: blocking functions.): from mutator code holding the domain lock, use [`caml_plat_lock_non_blocking`](sym:caml_plat_lock_non_blocking), which tries the lock and otherwise enters a blocking section before blocking.

## Backup threads

A domain blocked in a system call does not poll, so on its own it would never join an STW section, and every other domain would wait for it. A **backup thread** is a helper OS thread, one per domain, that serves STW interrupts on the domain's behalf while the domain's thread is in a blocking section. The design is in Note [Backup threads]; the essentials follow.

- The thread is created by [`install_backup_thread_exn`](sym:install_backup_thread_exn) with all signals blocked, and detached. Domain 0 gets one only when it first spawns a domain; every other domain gets one at start-up.
- Its mailbox, `backup_thread_msg`, follows this state machine:

```text
              BT_INIT <---------------------------------------------+
                 |                                                  |
     install_backup_thread_exn (domain's thread)                    |
                 v                                                  |
   +----> BT_ENTERING_OCAML ----------------------+                 |
   |             |                                |                 |
   |   caml_bt_exit_ocaml                caml_domain_terminate      |
   |   (entering a blocking section)     (holding the domain lock)  |
   |             v                                v                 |
   +----- BT_IN_BLOCKING_SECTION             BT_TERMINATE ----------+
   caml_bt_enter_ocaml                          backup thread
   (leaving a blocking section)                 acknowledges
```

- In `BT_IN_BLOCKING_SECTION`, [`backup_thread_func`](sym:backup_thread_func) sleeps on `interruptor.cond`. [`caml_send_interrupt`](sym:caml_send_interrupt) sets `interrupt_pending` and then broadcasts that condition under `interruptor.lock`; the backup thread re-checks both its mailbox and `interrupt_pending` under the same lock before sleeping, so no wake-up is lost. When an interrupt is pending it *tries* to take the domain lock. If that succeeds it runs [`stw_handler`](sym:stw_handler) as the domain (it set its own `caml_state` and `domain_self` to the domain's at start-up), then releases the lock. If it fails, the domain's thread has taken the lock back and will serve the interrupt at its next poll.
- In `BT_ENTERING_OCAML` the backup thread has nothing to do. It blocks taking the domain lock, which the running thread holds, and if it gets the lock while the mailbox still says `BT_ENTERING_OCAML` (during a systhread yield, for example) it waits on `domain_cond`, which [`caml_bt_exit_ocaml`](sym:caml_bt_exit_ocaml) signals.

The consequence that matters for anyone writing STW code is that an STW callback, and the [`caml_poll_gc_work`](sym:caml_poll_gc_work) call that `stw_handler` makes afterwards, can run on a different OS thread from the domain's mutator. That poll may run a minor collection or a major slice, so GC work for a blocked domain really does happen on its backup thread. Such code must not depend on the identity of the thread (other thread-local variables, the signal mask, systhreads' notion of the current thread); [`caml_thread_interrupt_hook`](sym:caml_thread_interrupt_hook), for example, does nothing when [`caml_bt_is_self`](sym:caml_bt_is_self) holds. Leaving a blocking section can wait in `caml_acquire_domain_lock` while the backup thread finishes such work; that is the intended hand-off.

With systhreads, [`st_bt_lock_release`](sym:st_bt_lock_release) moves the mailbox to `BT_IN_BLOCKING_SECTION` only when no other systhread is waiting for the master lock; otherwise the next systhread will take the domain lock and serve interrupts itself. [`st_thread_yield`](sym:st_thread_yield) releases the domain lock for a waiting systhread without messaging the backup thread.

When a domain terminates, [`terminate_backup_thread`](sym:terminate_backup_thread) posts `BT_TERMINATE` and wakes both condition variables; the backup thread acknowledges by writing `BT_INIT` and exits. A new domain that reuses the slot waits for that acknowledgement in `install_backup_thread_exn` before starting its own backup thread ([#14303](https://github.com/ocaml/ocaml/pull/14303)).

## Interrupts

### The interrupt word

The minor heap allocation limit doubles as the interrupt flag. Native code allocates by decrementing `young_ptr` and comparing it with [`young_limit`](sym:runtime/caml/domain_state.tbl:young_limit); a compiler-inserted poll performs the same comparison without allocating (see Note [Polling and safepoints] and [Chapter 4](04-allocation.md)). Storing the largest possible value, `UINTNAT_MAX`, into `young_limit` makes the next allocation or poll fail, which enters the runtime. Because `young_limit` serves this second purpose, we call it the **interrupt word**. The rule, stated in [`domain_state.tbl`](src:runtime/caml/domain_state.tbl#text=Setting [young_limit] to UINTNAT_MAX can be), is that any thread may at any time set `young_limit` to `UINTNAT_MAX`, but only the domain itself may set it to anything else, and only through [`caml_reset_young_limit`](sym:caml_reset_young_limit). The field has been atomic since [#10945](https://github.com/ocaml/ocaml/pull/10945). Note [Allocation triggers and young_limit] describes the other values it takes.

There are three ways to interrupt:

- `interrupt_domain` stores `UINTNAT_MAX` with release ordering through the target's `interrupt_word` pointer: interrupting another domain.
- [`caml_interrupt_self`](sym:caml_interrupt_self) does a relaxed store on the current domain. GC requests ([`caml_request_minor_gc`](sym:caml_request_minor_gc), [`caml_request_major_slice`](sym:caml_request_major_slice)) and the systhreads tick thread use it.
- [`caml_interrupt_all_signal_safe`](sym:caml_interrupt_all_signal_safe) interrupts every initialised slot. It is async-signal-safe. [`caml_record_signal`](sym:caml_record_signal) uses it, because the thread that receives a POSIX signal is not necessarily a good one to run the OCaml handler, and so does `advance_global_major_slice_epoch`, to ask every domain for a major slice.

An STW interrupt carries one more bit of information. [`caml_send_interrupt`](sym:caml_send_interrupt) does three things, in this order:

1. set the target's `interrupt_pending` flag (release);
2. broadcast the target's `interruptor.cond` under `interruptor.lock`, waking a backup thread or a parent waiting in `caml_domain_spawn`;
3. set the target's `young_limit` to `UINTNAT_MAX`.

Signals and major-slice requests set only `young_limit`: they ask the domain to poll. Only `caml_send_interrupt` sets `interrupt_pending`, which asks the domain to join the current STW section. [`caml_incoming_interrupts_queued`](sym:caml_incoming_interrupts_queued) reads it.

### How a domain notices

- **OCaml code.** A failed allocation or poll calls `caml_call_gc`, then [`caml_garbage_collection`](sym:caml_garbage_collection), which issues an acquire fence (pairing with the release store of step 3) and either processes pending actions (for a poll) or takes the allocation slow path. Both reach [`caml_handle_gc_interrupt`](sym:caml_handle_gc_interrupt): if `interrupt_pending` is set, call [`caml_handle_incoming_interrupts`](sym:caml_handle_incoming_interrupts), which clears the flag and runs `stw_handler`; then call `caml_poll_gc_work` to perform any requested minor collection or major slice, and reset `young_limit`.
- **C code** polls with `Caml_check_gc_interrupt` or [`caml_process_pending_actions`](sym:caml_process_pending_actions). C code that runs for a long time without allocating, polling or releasing the domain lock delays every STW section for its whole duration; nothing preempts it.
- **Blocking sections** are covered by the backup thread.
- **Waits inside the runtime** must check `interrupt_pending` explicitly, because nobody reads their `young_limit`. Examples are the spawn handshake above, the loops in `caml_finish_sweeping` and `empty_mark_stack`, a failed STW attempt (below), and `Domain.cpu_relax`, whose primitive [`caml_ml_domain_cpu_relax`](sym:caml_ml_domain_cpu_relax) serves a pending interrupt or else executes a CPU spin-wait hint (`cpu_relax`, for example `pause` on x86).

[`caml_do_pending_actions_res`](sym:caml_do_pending_actions_res) orders the work: first the non-delayable actions (STW interrupts and GC requests, through `caml_handle_gc_interrupt`), which never run OCaml code; then the delayable ones (signal handlers, memprof callbacks, finalisers, systhread yield), which may. The comment "Pending asynchronous actions" in [`runtime/signals.c`](src:runtime/signals.c#text=Pending asynchronous actions) explains when delayable actions are postponed.

### Not losing an interrupt

When a domain has served its requests it must put `young_limit` back to its trigger value, and that store could overwrite an interrupt that arrived meanwhile. [`caml_reset_young_limit`](sym:caml_reset_young_limit) therefore uses an atomic exchange rather than a store, and only afterwards re-reads `interrupt_pending`, `requested_minor_gc`, `requested_major_slice` and the major-slice epoch, re-interrupting itself if any of them asks for work. An interrupter writes `interrupt_pending` before `young_limit`. If the exchange overwrote the interrupter's `UINTNAT_MAX`, it read that value, and its acquire half then guarantees that the re-read sees `interrupt_pending` set. `caml_reset_young_limit` also sets `action_pending`, so that delayable actions are examined after every minor collection and major slice.

## Stop-the-world sections

### Terminology

- An **STW section** runs one **STW callback** on every participant. The callback receives the domain's state, an argument, the number of participants and an array of their states.
- The domain that starts a section is its **leader**.
- The **STW critical section** is the part of the callback between its start and its last barrier ([`runtime/caml/domain.h`](src:runtime/caml/domain.h#text=Function naming conventions for STW callbacks)). During that interval no participant's mutator is running. Code after the last barrier, or a callback with no barrier at all, has no such guarantee: each domain leaves the section, and resumes its mutator, as soon as its own callback returns.

The same comment defines naming conventions used across the runtime: `stw_*` for callbacks, `*_from_stw` for functions that may only be called inside an STW critical section, and `*_from_stw_single` for those that must also run on one domain at a time, typically the last one to arrive at a barrier ([#12619](https://github.com/ocaml/ocaml/pull/12619)).

### The request

There is exactly one [`stw_request`](sym:stw_request) in the process. Its fields are:

| Field | Meaning |
|---|---|
| `domains_still_running` | the **entry barrier**, a single-sense barrier that participants pass before running the callback |
| `num_domains_still_processing` | atomic count of participants that have not yet returned from the callback |
| `callback`, `data` | the STW callback and its argument |
| `enter_spin_callback`, `enter_spin_data` | optional useful work to do while waiting at the entry barrier |
| `num_domains` | the participant count, fixed by the leader |
| `barrier` | the **global barrier**, a sense-reversing barrier used inside callbacks |
| `participating` | the participants' `caml_domain_state` pointers, filled by the leader |

Next to it, [`stw_leader`](sym:stw_leader) is 0 or the leader's `dom_internal`, and [`all_domains_lock`](sym:all_domains_lock) with `all_domains_cond` protects leader election and the participant set. The invariants that make a single, reused request record safe are collected in Note [Stop-the-world sections].

### Becoming the leader: what "try" means

Every section is started by [`caml_try_run_on_all_domains_with_spin_work`](sym:caml_try_run_on_all_domains_with_spin_work), or by its wrappers [`caml_try_run_on_all_domains`](sym:caml_try_run_on_all_domains) (synchronous, no spin work) and [`caml_try_run_on_all_domains_async`](sym:caml_try_run_on_all_domains_async). Its arguments are a `sync` flag, the callback and its argument, an optional `leader_setup` function, and optional spin work. The would-be leader:

1. gives up at once if `stw_leader` is already set or if `caml_plat_try_lock(&all_domains_lock)` fails: it calls `caml_handle_incoming_interrupts` and returns 0;
2. under the lock, gives up the same way if a leader appeared meanwhile, and waits on `requests_suspended_cond` if a domain creation has suspended new sections;
3. sets `stw_leader` to itself (release);
4. fills `stw_request`, taking `num_domains` from `stw_domains.active_domains`, and resets the entry barrier if the section is synchronous and has more than one participant;
5. runs `leader_setup`, before any other domain knows about the section;
6. records every active domain in `participating` and calls `caml_send_interrupt` on every one but itself;
7. releases `all_domains_lock`, arrives at the entry barrier (synchronous sections only), runs the callback, and leaves (below).

The function is called *try* because it can return 0 without running the handler: when another domain is leader, or when `all_domains_lock` is busy (a concurrent attempt, a domain being created, a terminating domain checking whether it may leave, or the last domain of a section clearing `stw_leader`). A loser must not block on the lock: the winner may be waiting for the loser at its entry barrier, so blocking would deadlock. Instead it serves its own interrupt, if one has arrived, which makes it take part in the winner's section, and returns 0.

The leader sets `stw_leader` before sending interrupts, so a loser can return 0 before its interrupt has arrived, having taken part in nothing; it will be interrupted at its next poll. A return value of 0 therefore says only "my callback did not run". Callers state their goal as a postcondition and loop until it holds, because another domain's section, of the same kind or not, may achieve it:

- [`caml_empty_minor_heaps_once`](sym:caml_empty_minor_heaps_once) loops until `caml_minor_cycles_started` changes;
- [`caml_finish_major_cycle`](sym:caml_finish_major_cycle) loops until `caml_major_cycles_completed` changes;
- [`caml_update_minor_heap_max`](sym:caml_update_minor_heap_max) loops until the reservation is large enough;
- `caml_poll_gc_work` keeps `requested_global_major_slice` set until its asynchronous section succeeds ([#11903](https://github.com/ocaml/ocaml/pull/11903)).

### The entry barrier and spin work

A synchronous section begins with every participant arriving at the entry barrier: the leader after releasing the lock, the others in [`stw_handler`](sym:stw_handler) when they notice their interrupt. [`stw_api_barrier`](sym:stw_api_barrier) increments the arrival count; the participant that brings it to `num_domains` releases the barrier, and the others wait in [`stw_wait_for_running`](sym:stw_wait_for_running), in three stages:

1. if the request has an `enter_spin_callback`, call it repeatedly while the barrier is unreleased, for up to `Max_spins_medium` (300) iterations or until it returns 0 (no more useful work);
2. spin on the barrier for up to `Max_spins_long` (1000) iterations;
3. block on the barrier's futex.

The only section with spin work is the minor collection: [`caml_try_empty_minor_heap_on_all_domains`](sym:caml_try_empty_minor_heap_on_all_domains) passes [`caml_do_opportunistic_major_slice`](sym:caml_do_opportunistic_major_slice), so domains that arrive early do a little marking or sweeping while slower domains reach a poll. The entry barrier is what makes the callback start in a world where every participant has stopped its mutator; for the minor collection, this is the point after which young objects can be moved ([Chapter 6](06-minor-gc.md)).

### Inside the callback: global barriers

Within a callback, participants synchronise on `stw_request.barrier` through [`caml_global_barrier`](sym:caml_global_barrier) (which does nothing when there is a single participant) and [`caml_enter_global_barrier`](sym:caml_enter_global_barrier). The number of parties must be the callback's participant count; a debug assertion checks it against `stw_request.num_domains`.

The barrier is **sense-reversing**: its arrival word holds a count and a sense bit (`BARRIER_SENSE_BIT`). The last party to arrive "flips" the barrier ([`caml_plat_barrier_flip`](sym:caml_plat_barrier_flip)): it stores the opposite sense with a zero count into the arrival word, then exchanges the new sense into the futex word, waking sleepers only if some thread had marked the futex as contended. Waiters spin for a while (`Max_spins_long` with exactly two participants, `Max_spins_medium` otherwise) and then block until the sense changes. Because the reset is part of the flip, the same barrier can be used any number of times in a row without a separate reset step, which would itself need synchronisation.

The macro [`Caml_global_barrier_if_final`](sym:Caml_global_barrier_if_final) runs a block of code on the last party to arrive, *before* the others are released:

```c
Caml_global_barrier_if_final(participating_count) {
  uintnat new_minor_wsz = (uintnat) minor_wsz_data;
  domain_resize_heaps_reservation_from_stw_single(new_minor_wsz);
}
```

(from [`stw_resize_minor_heaps_reservation`](sym:stw_resize_minor_heaps_reservation)). The body is a single-threaded region with every participant stopped, which is what the `*_from_stw_single` functions need. The memory-ordering contract of these barriers is stated in the "Barriers" comment in [`runtime/caml/platform.h`](src:runtime/caml/platform.h#text=A barrier is an object used to synchronise a variable number of): leaving a barrier synchronises with everything the other parties did before arriving, and the final party's code between its arrival and the release is covered too.

### Leaving the section

Each participant leaves as soon as its callback returns, by calling [`decrement_stw_domains_still_processing`](sym:decrement_stw_domains_still_processing). The domain that brings `num_domains_still_processing` to zero takes `all_domains_lock`, clears `stw_leader`, broadcasts `all_domains_cond` (waking a waiting `domain_create`) and releases the lock. Non-leaders then call `caml_poll_gc_work`, because a domain that was blocked or waiting only ran the interrupt handler and would otherwise not notice work that the callback requested.

This is why `stw_request` can be reused. The section ends when its *last* participant leaves, not when the leader's callback returns, and no new leader can be elected while `stw_leader` is set. So no participant, however slow, can read a `callback`, `data` or `num_domains` that belongs to the next section. The leader cannot simply hold `all_domains_lock` for the whole section and release it at the end, because the last domain out is generally not the leader, and a POSIX mutex must be unlocked by the thread that locked it; hence the condition variable.

### A section, step by step

Three domains: L starts a minor collection, D1 is running OCaml code, D2's thread is blocked in a system call.

```text
 L (leader)                 D1 (running OCaml)         D2 (blocked; backup thread)
 ----------                 ------------------         ---------------------------
 try_lock all_domains_lock
 stw_leader := L
 fill stw_request,
 reset entry barrier,
 leader_setup
 interrupt D1 ------------> pending := 1,
                            young_limit := MAX
 interrupt D2 ------------------------------------->   pending := 1, broadcast cond,
                                                       young_limit := MAX
 unlock all_domains_lock
 arrive (1 of 3)            ...runs to next poll...    backup thread wakes,
 spin work (opportunistic                              try_lock domain_lock: ok,
   major slices), spin,     poll fails:                stw_handler:
   then futex wait          caml_handle_gc_interrupt,  arrive (2 of 3), wait
                            stw_handler:
                            arrive (3 of 3): release
======================== entry barrier released ===============================
 callback                   callback                   callback
   ... caml_global_barrier(3): all three meet, possibly several times ...
 return:                    return:                    return:
 still_processing 3 -> 2    still_processing 2 -> 1    still_processing 1 -> 0,
 resume mutator             caml_poll_gc_work,         last out: stw_leader := 0,
                            resume mutator             broadcast all_domains_cond;
                                                       caml_poll_gc_work; unlock
                                                       domain_lock, sleep again
```

The order of arrival and departure is arbitrary: any participant can release the entry barrier, and any can be last out.

### Asynchronous sections

With `sync` set to 0 there is no entry barrier. The leader does not reset it and does not arrive; the other participants find it in the released state left by the previous synchronous section (or by its static initialiser) and go straight to the callback. This works only because the entry barrier is always released between sections (wrinkle W3 of Note [Stop-the-world sections]). An asynchronous section still holds `stw_leader` until its last participant leaves, so it is serialised with every other section.

The only asynchronous section is [`stw_global_major_slice`](sym:stw_global_major_slice), whose callback just sets `requested_major_slice`. Its purpose is the `caml_poll_gc_work` call that every non-leader makes when it leaves: idle domains, and domains blocked in a system call (through their backup thread), then do their share of major GC work ([#11903](https://github.com/ocaml/ocaml/pull/11903); see [Chapter 8](08-major-gc.md) for pacing).

### Futexes, latches and barriers

Since [#12579](https://github.com/ocaml/ocaml/pull/12579) (OCaml 5.3) STW waits are built on three small primitives in [`runtime/platform.c`](src:runtime/platform.c):

- A **futex** is a 32-bit word that a thread can sleep on while it holds a given value, and that another thread can wake. The native implementations are `futex` on Linux and OpenBSD, `_umtx_op` on FreeBSD and `WaitOnAddress` on Windows; elsewhere (including macOS) a mutex and a condition variable emulate it ([`caml_plat_futex_wait`](sym:caml_plat_futex_wait)).
- A **latch** is a futex used as a boolean with three values: released, unreleased, and unreleased with at least one waiter. Releasing it ([`caml_plat_latch_release`](sym:caml_plat_latch_release)) costs one atomic exchange, plus a system call only if someone is actually blocked.
- A **barrier** ([`caml_plat_barrier`](sym:caml_plat_barrier)) is an arrival counter plus a futex. Used single-sense, the futex is a latch (the entry barrier); used sense-reversing, the futex holds the sense bit plus a "someone is blocked" bit (the global barrier).

The pattern everywhere is to spin a bounded number of times (the `SPIN_WAIT_NTIMES` and `SPIN_WAIT_BOUNDED` macros and the `Max_spins_*` constants in [`runtime/caml/platform.h`](src:runtime/caml/platform.h)), doing useful work if there is any, and then block in the kernel, so that a domain that is slow to reach a safepoint does not cost the others a busy-waiting core. The minor collector uses the same primitives for its own end-of-collection barrier, and does opportunistic major work while it waits there ([`minor_gc_leave_barrier`](sym:minor_gc_leave_barrier)).

### Interaction with creation and termination

The participant set changes in three ways, all ordered against sections by `all_domains_lock`:

- **Joining.** `domain_create` holds the lock from before it parks a slot until after it activates it, and starts only when `stw_leader` is 0. A section either counted the new domain from its start, or does not know about it at all. While the child waits, its parent keeps serving interrupts.
- **Leaving.** A terminating domain leaves only after observing, under the lock, that it has no pending interrupt. A leader sets the pending flag of every participant it counts before it releases the lock, so a domain that has been counted always takes part. Cleanup after leaving runs concurrently with later sections, which do not include it, so it must not touch state "protected by STW" (see the specification comment above `caml_try_run_on_all_domains_with_spin_work`).
- **Starvation.** `domain_create` can suspend new STW requests, as described in [Creating a domain](#creating-a-domain).

## GC parameters: per-domain or global

`OCAMLRUNPARAM` is parsed once at startup ([`caml_parse_ocamlrunparam`](sym:caml_parse_ocamlrunparam)) into `caml_params`, and [`caml_init_gc`](sym:caml_init_gc) installs the values. At run time, [`caml_gc_set`](sym:caml_gc_set) changes them:

| Parameter | Scope | How it changes |
|---|---|---|
| `space_overhead` (`o`) | global | relaxed atomic store to `caml_percent_free`, read by each domain's pacing computation |
| `verbose` (`v`) | global | relaxed atomic store |
| `custom_major_ratio`, `custom_minor_ratio`, `custom_minor_max_size` (`M`, `m`, `n`) | global | relaxed atomic stores |
| `stack_limit` (`l`) | global | [`caml_change_max_stack_size`](sym:caml_change_max_stack_size), checked only against the calling fiber's current stack |
| `minor_heap_size` (`s`) | per domain | see below |
| `max_domains` (`d`) | global | startup only |
| `major_heap_increment`, `max_overhead`, `allocation_policy`, `window_size` | none | ignored in OCaml 5 |

None of the global parameters needs an STW section: each is an independent word that domains read when they need it. `minor_heap_size` is different. Each domain's arena is committed inside its slice of a reservation that has room for `max_domains` slices of [`caml_minor_heap_max_wsz`](sym:caml_minor_heap_max_wsz) words each. Growing one domain's arena beyond that maximum requires remapping the whole reservation, which is done by an STW section, [`stw_resize_minor_heaps_reservation`](sym:stw_resize_minor_heaps_reservation):

1. every participant empties its minor heap and frees its arena;
2. the last domain to reach the barrier unmaps the reservation and maps a larger one, possibly at a different address, recomputing every slot's bounds;
3. each domain commits a new arena *of its previous size*, from its own thread, for NUMA locality.

Then [`caml_set_minor_heap_size`](sym:caml_set_minor_heap_size) resizes only the calling domain's arena, outside any section. So `Gc.set` with a new `minor_heap_size` affects only the calling domain; `Gc.get` reports the calling domain's size; and new domains always start with the size given at startup, not the size their parent has now. The documentation of `Gc.control` says that the program's total minor heap is the sum of the active domains' heap sizes, which matches. The details are in Note [minor heap layout].

## Changes since the paper

- **Interrupts.** The paper (§4.3.1) gives each domain a multiple-producer single-consumer queue of interrupt requests, also used to signal stop-the-world phases. The queues are gone: since [ocaml-multicore#583](https://github.com/ocaml-multicore/ocaml-multicore/pull/583) (2021) a domain has a single `interrupt_pending` flag, and the only remote request left, "join the current STW section", gets its payload from the global `stw_request`. The read faults that the queues mainly served disappeared with the concurrent minor collector ([Chapter 6](06-minor-gc.md)).
- **Serialising STW requests.** The paper (§4.4.1) says only that minor and major STW requests "are serialized so that only one can be executing at a given time". The implementation does this with `stw_leader` and a try-lock on `all_domains_lock` (the try-lock dates from [ocaml-multicore#601](https://github.com/ocaml-multicore/ocaml-multicore/pull/601), 2021): a request can fail, the loser joins the winner's section, and callers retry until a postcondition holds. The protocol was documented in [#11072](https://github.com/ocaml/ocaml/pull/11072) (2022).
- **Maximum number of domains.** The paper (§4.3.2) fixes the maximum number of domains and the maximum minor heap size at build time (128 domains of at most 16 MB each on 64-bit, reserving 4 GB of address space). Both are now runtime quantities: `max_domains` is `OCAMLRUNPARAM` `d` ([#13272](https://github.com/ocaml/ocaml/pull/13272), OCaml 5.3), and the reservation is resized by an STW section when a domain asks for a larger minor heap ([#11082](https://github.com/ocaml/ocaml/pull/11082)).
- **Opportunistic work.** The paper (§3.5) does opportunistic marking or sweeping when a domain yields in a spin loop and at STW entry waits, and lists "stop-the-world leave waits" as future work. Today `Domain.cpu_relax` does no GC work: it only serves a pending STW interrupt or executes a spin-wait hint. Entry waits do opportunistic major slices, for minor collections only, and so does the wait at the minor collector's end barrier, which is a leave wait for that one section.
- **Blocking sections and backup threads.** The paper does not discuss how a domain blocked in a system call takes part in STW sections. Backup threads were added to Multicore OCaml in [ocaml-multicore#356](https://github.com/ocaml-multicore/ocaml-multicore/pull/356) (2020).
- **Waiting.** The STW barriers of the merged implementation were spin loops on atomic counters. [#12579](https://github.com/ocaml/ocaml/pull/12579) (OCaml 5.3) replaced them with futex-backed latches and sense-reversing barriers with bounded spinning, added `Caml_global_barrier_if_final`, and made `domain_create` suspend new STW requests so that domain creation cannot starve.
- **Idle domains.** A domain that is idle or blocked never polls, so it never does its share of major GC work. [#11903](https://github.com/ocaml/ocaml/pull/11903) (OCaml 5.1) added the asynchronous STW section that makes every domain, through its backup thread if necessary, run a major slice.
- **Domain life cycle.** The paper (§3.2.1) says that a terminating domain sweeps its pages back to a global pool and marks until its mark stack is empty. Termination now also orphans ephemerons, finalisers and heap statistics, loops until no section is counting on it, and leaves the participant set before tearing down its state (Note [Domain termination]). Creation goes through a parked state ([#14161](https://github.com/ocaml/ocaml/pull/14161), OCaml 5.5).
- **Signals.** Not discussed in the paper. A POSIX signal interrupts every domain ([`caml_record_signal`](sym:caml_record_signal)); whichever polls first runs the OCaml handler.

## Notes in the source

- Note [Stop-the-world sections] (runtime/domain.c) — the single `stw_request`: how participants are counted, why the last domain out ends a section, why the entry barrier is released between sections, and why requests are attempts.
- Note [Backup threads] (runtime/domain.c) — how a blocked domain serves STW sections, the domain lock as hand-off token, and the backup thread's state machine.
- Note [Domain termination] (runtime/domain.c) — the order of the steps in `caml_domain_terminate` and why each comes where it does.
- Note [minor heap layout] (runtime/domain.c) — the minor heap reservation, per-domain slices and arenas, and resizing.
- Note [Polling and safepoints] (asmcomp/polling.ml) — where the compiler inserts polls.
- Note [Allocation triggers and young_limit] (runtime/caml/domain_state.tbl) — the values `young_limit` takes, and what triggers a minor collection or a major slice.
- Note [Minor GC overview] (runtime/minor_gc.c) — the minor collection, the main user of STW sections.
