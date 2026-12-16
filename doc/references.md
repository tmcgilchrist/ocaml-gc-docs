# References

## Papers and design documents

- KC Sivaramakrishnan, Stephen Dolan, Leo White, Sadiq Jaffer, Tom Kelly,
  Anmol Sahoo, Sudha Parimala, Atul Dhiman and Anil Madhavapeddy.
  *Retrofitting Parallelism onto OCaml.* Proc. ACM Program. Lang. 4, ICFP,
  Article 113 (August 2020). <https://doi.org/10.1145/3408995>.
  "The paper" throughout this book.
- Stephen Dolan, KC Sivaramakrishnan and Anil Madhavapeddy. *Bounding Data
  Races in Space and Time.* PLDI 2018.
  <https://doi.org/10.1145/3192366.3192421>. The OCaml memory model, which
  the runtime implements (Note [MM]).
- KC Sivaramakrishnan, Stephen Dolan, Leo White, Tom Kelly, Sadiq Jaffer
  and Anil Madhavapeddy. *Retrofitting Effect Handlers onto OCaml.* PLDI
  2021. <https://doi.org/10.1145/3453483.3454039>. Fibers and
  continuations.
- Barry Hayes. *Ephemerons: A New Finalization Mechanism.* OOPSLA 1997.
  <https://doi.org/10.1145/263698.263733>. The origin of ephemerons.
- Lorenz Huelsbergen and Phil Winterbottom. *Very Concurrent Mark-&-Sweep
  Garbage Collection without Fine-Grain Synchronization.* ISMM 1998.
  <https://doi.org/10.1145/286860.286878>. The origin of the rotating
  colours (VCGC).
- Scott Schneider, Christos D. Antonopoulos and Dimitrios S. Nikolopoulos.
  *Scalable Locality-Conscious Multithreaded Memory Allocation.* ISMM 2006.
  <https://doi.org/10.1145/1133956.1133968>. The Streamflow allocator.
- Taiichi Yuasa. *Real-time garbage collection on general-purpose
  machines.* Journal of Systems and Software 11(3), 1990.
  <https://doi.org/10.1016/0164-1212(90)90084-Y>. The deletion barrier.
- Marc Feeley. *Polling Efficiently on Stock Hardware.* FPCA 1993.
  <https://doi.org/10.1145/165180.165205>. The original
  safepoint-insertion scheme discussed by the paper.
- Ben Gamari. *A Concurrent Garbage Collector for the Glasgow Haskell
  Compiler.* Well-Typed design document. The design of GHC's non-moving
  collector ([Chapter 14](14-ghc.md)).
- Ben Gamari. *Low-latency garbage collector merged for GHC 8.10.*
  Well-Typed blog, October 2019.
  <https://well-typed.com/blog/2019/10/nonmoving-gc-merge/>.
- Katsuhiro Ueno and Atsushi Ohori. *A fully concurrent garbage collector
  for functional programs on multicore processors.* ICFP 2016.
  <https://doi.org/10.1145/2951913.2951944>. The basis of GHC's design.

## Source and tooling

- The OCaml compiler: <https://github.com/ocaml/ocaml>. The `Changes`
  file records every runtime change with its pull request.
