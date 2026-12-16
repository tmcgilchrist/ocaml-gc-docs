# 2. Values, blocks and headers

The collector's view of memory is defined by a handful of macros in
[`runtime/caml/mlvalues.h`](src:runtime/caml/mlvalues.h). This chapter
describes the encoding of values, the layout of headers, how tags
determine what the collector does with a block, and the "no naked
pointers" rule that lets OCaml 5 work without a page table.

**Source files:** [`runtime/caml/mlvalues.h`](src:runtime/caml/mlvalues.h),
[`runtime/caml/gc.h`](src:runtime/caml/gc.h),
[`runtime/caml/address_class.h`](src:runtime/caml/address_class.h),
[`runtime/caml/shared_heap.h`](src:runtime/caml/shared_heap.h).

## 2.1 Values

A **value** ([`value`](sym:runtime/caml/mlvalues.h:value)) is a
word-sized integer. If its least significant bit is 1 it is an
**immediate**: an integer `n` is represented as `2n+1`
([`Is_long`](sym:Is_long)). Otherwise it is a pointer to the first field
of a block ([`Is_block`](sym:Is_block)). Since every block is
word-aligned, the low bit of a block pointer is always 0.

The collector never follows an immediate. Out-of-heap data can therefore
be hidden from it by setting the low bit of the pointer (see
[2.6](#26-no-naked-pointers)).

## 2.2 Blocks and headers

A **block** is one header word followed by **wosize** fields
(`Wosize_hd`). Sizes that include the header are called **whsize**;
sizes in bytes are bosize and bhsize. A value points to field 0, one word
past the header. `Hp_val` gives the header's address and
[`Hd_val`](sym:Hd_val) reads it.

```text
64-bit header (HEADER_RESERVED_BITS = R, usually 0):

 63        64-R 63-R                     10  9    8  7          0
+------------+----------------------------+--------+-------------+
|  reserved  |           wosize           | colour |     tag     |
+------------+----------------------------+--------+-------------+
                                            2 bits     8 bits

              value v
                 |
                 v
+--------+--------+--------+-- ... --+
| header | field 0| field 1|         |
+--------+--------+--------+-- ... --+
```

The **tag** (8 bits, `Tag_hd`) says how to interpret the fields. The
**colour** (2 bits, `Color_hd`) is owned by the major collector
([Chapter 8](08-major-gc.md)). Colour constants are stored pre-shifted,
so `Color_hd(hd)` is simply `hd & HEADER_COLOR_MASK`. The **reserved**
bits are absent unless the compiler is configured with
`--enable-reserved-header-bits=R`. They exist for tools such as
profilers that want to attach information to blocks, and the collector
preserves them. Headers are built with
[`Make_header`](sym:Make_header) and
[`Make_header_with_reserved`](sym:Make_header_with_reserved).

### Headers are shared mutable state

In OCaml 4 only the single collector ever wrote a header. In OCaml 5,
several domains can be marking at the same time as the mutators run, so a
header can be written by:

- any marking domain, which changes its colour from UNMARKED to MARKED
  (or, for some objects, takes a temporary lock by setting it to
  NOT_MARKABLE);
- the minor collector, which overwrites the header of a promoted young
  block with a forwarding marker;
- the mutator, when it forces a lazy value, which changes the tag.

All header reads therefore go through `Hd_val`, a relaxed atomic load.
Colour updates are relaxed atomic stores when every writer would store the
same value. A compare-and-swap is used when two different updates may race,
as with lazy values ([Chapter 9](09-weak-final-lazy.md)) and continuations
([Chapter 10](10-fibers.md)). For this reason OCaml 5 removed
`Obj.set_tag` and `Obj.truncate`, which wrote headers from the mutator
without synchronisation.

## 2.3 Tags

Tags at or above [`No_scan_tag`](sym:No_scan_tag) (251) mark blocks whose
contents are not values; the collector never looks inside them. Below
`No_scan_tag`, every field is a value, with the exceptions in the table.

| Tag | Name | Collector's treatment |
|---|---|---|
| 0–243 | ordinary blocks (tuples, records, constructors, arrays) | scan every field |
| 244 | [`Forcing_tag`](sym:Forcing_tag) | a lazy value being forced; scanned, but the marking loop uses a CAS on the header (Note [Marking lazy values]) |
| 245 | [`Cont_tag`](sym:Cont_tag) | a continuation; marking it also scans the fiber stack it owns (Note [Continuation marking]) |
| 246 | [`Lazy_tag`](sym:Lazy_tag) | an unforced lazy value; as `Forcing_tag` |
| 247 | [`Closure_tag`](sym:Closure_tag) | scan only the environment, from `Start_env_closinfo` onwards; code pointers and the closure-info word are skipped |
| 248 | [`Object_tag`](sym:Object_tag) | scan every field |
| 249 | [`Infix_tag`](sym:Infix_tag) | never the tag of an allocated block: an *infix header* inside a closure block, so that a pointer into the middle of a set of mutually recursive closures has a header. The collector maps such a pointer back to the enclosing closure using `Infix_offset_hd` |
| 250 | [`Forward_tag`](sym:Forward_tag) | a forced lazy value; field 0 is the result. The minor collector may *short-circuit* a pointer to it, replacing the pointer with field 0 (see [Chapter 6](06-minor-gc.md)) |
| 251 | [`Abstract_tag`](sym:Abstract_tag) | not scanned (equal to `No_scan_tag`) |
| 252 | [`String_tag`](sym:String_tag) | not scanned |
| 253 | [`Double_tag`](sym:Double_tag) | not scanned |
| 254 | [`Double_array_tag`](sym:Double_array_tag) | not scanned |
| 255 | [`Custom_tag`](sym:Custom_tag) | not scanned; field 0 points to a C `struct custom_operations`, which may have a finaliser ([Chapter 9](09-weak-final-lazy.md)) |

A closure's second field, the closure-info word
([`Closinfo_val`](sym:Closinfo_val)), packs the arity and the index of
the first environment field. Its low bit is 1, so it reads as an
immediate. The scanner relies on it to skip the code-pointer part of the
block.

Ephemerons and weak arrays use `Abstract_tag`. They are recognised by
membership of the per-domain ephemeron lists, not by their tag
([Chapter 9](09-weak-final-lazy.md)).

## 2.4 Colours

The two colour bits hold one of four encodings. The global structure
[`caml_global_heap_state`](sym:caml_global_heap_state) records which
of the encodings 0, 1 and 2 currently means MARKED, UNMARKED and GARBAGE.
The mapping rotates at the end of every major cycle. The fourth encoding,
3, is always **NOT_MARKABLE** ([`NOT_MARKABLE`](sym:NOT_MARKABLE)) and
never rotates. It is used for:

- **static data** emitted by the native compiler. Structured constants
  and module blocks are given headers with colour bits 3 (called "black"
  in [`asmcomp/cmm_helpers.ml`](src:asmcomp/cmm_helpers.ml#text=let caml_black)),
  so the marker leaves them alone;
- **out-of-heap blocks** built by C code with
  [`Caml_out_of_heap_header`](sym:Caml_out_of_heap_header);
- **free slots** in pools (Note [Pools and free runs]);
- a transient lock while a continuation's stack is being scanned
  (Note [Continuation marking]).

[Chapter 8](08-major-gc.md) explains how the colours are used: Note [Colours and colour
rotation].

## 2.5 Young and old

A value is **young** if it points into some domain's minor heap, and
**old** otherwise. All minor heaps lie in one reserved address range, so
[`Is_young`](sym:Is_young) is a pair of comparisons against
`caml_minor_heaps_start` and `caml_minor_heaps_end` (Note [minor heap
layout]). Note that a pointer into *another* domain's minor heap is also
young. [Chapter 6](06-minor-gc.md) explains why such pointers are allowed.

There is no test for "is in the major heap". The collector does not need
one, because of the rule in the next section.

## 2.6 No naked pointers

A **naked pointer** is a word with a 0 low bit that points to memory
without a valid OCaml header, typically memory allocated by C. OCaml 4
tolerated naked pointers by looking every address up in a page table
before following it. OCaml 5 forbids them. A page table shared by all
domains would need synchronisation on every lookup and on every heap
growth.

The rule is stated in [`runtime/caml/address_class.h`](src:runtime/caml/address_class.h#text=Multicore runtime supports only)
and is short. Every word the collector can reach is either:

- an immediate;
- a pointer into a minor heap;
- a pointer to a well-formed block, with a valid header, outside the
  minor heaps. The block may be in the major heap, in static data, or
  outside the heap; if outside, its colour must be NOT_MARKABLE so the
  collector does not try to mark it.

C code that needs to hold a foreign pointer has three options: box it in
an `Abstract_tag` or `Custom_tag` block, give the foreign memory a
NOT_MARKABLE header, or set the pointer's low bit so it reads as an
immediate. The marker reads the header of every block it reaches without
checking where the block lives. It marks the block only if the colour is
UNMARKED, and it never sees GARBAGE, because nothing reachable can be
GARBAGE ([Chapter 8](08-major-gc.md)).

## 2.7 Sizes that matter to the collector

| Constant | Value | Meaning |
|---|---|---|
| [`Max_young_wosize`](sym:Max_young_wosize) | 256 | larger blocks are allocated directly in the major heap |
| [`Minor_heap_def`](sym:Minor_heap_def) | 262144 words | default minor heap size per domain (`OCAMLRUNPARAM=s`) |
| [`POOL_WSIZE`](sym:POOL_WSIZE) | 4096 words | size of a pool |
| [`SIZECLASS_MAX`](sym:SIZECLASS_MAX) | 128 words | largest whsize allocated in pools; larger blocks are large allocations |
| [`NUM_SIZECLASSES`](sym:NUM_SIZECLASSES) | 32 | number of size classes |
| [`Percent_free_def`](sym:Percent_free_def) | 120 | default space overhead (`OCAMLRUNPARAM=o`) |
| [`Max_domains_def`](sym:Max_domains_def) | 128 (64-bit), 16 (32-bit) | default maximum number of domains (`OCAMLRUNPARAM=d`) |
