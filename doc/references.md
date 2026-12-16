# References

## Papers and design documents

- KC Sivaramakrishnan, Stephen Dolan, Leo White, Sadiq Jaffer, Tom Kelly,
  Anmol Sahoo, Sudha Parimala, Atul Dhiman and Anil Madhavapeddy.
  *Retrofitting Parallelism onto OCaml.* Proc. ACM Program. Lang. 4, ICFP,
  Article 113 (August 2020). <https://doi.org/10.1145/3408995>.
  "The paper" throughout this book.
- Stephen Dolan, KC Sivaramakrishnan and Anil Madhavapeddy. *Bounding Data
  Races in Space and Time.* PLDI 2018. The OCaml memory model, which the
  runtime implements (Note [MM]).
- KC Sivaramakrishnan, Stephen Dolan, Leo White, Tom Kelly, Sadiq Jaffer
  and Anil Madhavapeddy. *Retrofitting Effect Handlers onto OCaml.* PLDI
  2021. Fibers and continuations.
- Lorenz Huelsbergen and Phil Winterbottom. *Very Concurrent Mark-&-Sweep
  Garbage Collection without Fine-Grain Synchronization.* ISMM 1998. The
  origin of the rotating colours (VCGC).
- Scott Schneider, Christos D. Antonopoulos and Dimitrios S. Nikolopoulos.
  *Scalable Locality-Conscious Multithreaded Memory Allocation.* ISMM 2006.
  The Streamflow allocator.
- Taiichi Yuasa. *Real-time garbage collection on general-purpose
  machines.* Journal of Systems and Software 11(3), 1990. The deletion
  barrier.
- Marc Feeley. *Polling Efficiently on Stock Hardware.* FPCA 1993. The
  original safepoint-insertion scheme discussed by the paper.
- Ben Gamari. *A Concurrent Garbage Collector for the Glasgow Haskell
  Compiler.* Well-Typed design document. The design of GHC's non-moving
  collector ([Chapter 14](14-ghc.md)).
- Ben Gamari. *Low-latency garbage collector merged for GHC 8.10.*
  Well-Typed blog, October 2019.
  <https://well-typed.com/blog/2019/10/nonmoving-gc-merge/>.
- Katsuhiro Ueno and Atsushi Ohori. *A fully concurrent garbage collector
  for functional programs on multicore processors.* ICFP 2016. The basis
  of GHC's design.

## Source and tooling

- The OCaml compiler: <https://github.com/ocaml/ocaml>. The `Changes`
  file records every runtime change with its pull request.
- Nick Barnes, *Inside OCaml*: <https://github.com/NickBarnes/inside-ocaml>.
