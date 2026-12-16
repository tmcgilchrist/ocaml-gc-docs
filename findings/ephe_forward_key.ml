
let n = 3000
let lazies = Array.init n (fun i -> lazy (Array.make 3 (Sys.opaque_identity i)))
let ephes = Array.map (fun l -> Ephemeron.K1.make l (ref 0)) lazies
let () =
  Gc.full_major ();
  for i = 0 to n - 1 do
    Gc.minor ();
    ignore (Sys.opaque_identity (Lazy.force lazies.(i)));
    ignore (Gc.major_slice 100_000)
  done;
  Gc.minor ();
  for _ = 1 to 200_000 do ignore (Sys.opaque_identity (Array.make 3 (-1))) done;
  let short = ref 0 and bad = ref 0 in
  Array.iteri (fun i e ->
    match Obj.Ephemeron.get_key (Obj.magic e : Obj.Ephemeron.t) 0 with
    | None -> ()
    | Some k ->
      if Obj.tag k <> Obj.forward_tag then begin
        incr short;
        let a : int array = Obj.obj k in
        if Obj.size k <> 3 || a.(0) <> i then incr bad
      end) ephes;
  Printf.printf "short-circuited keys: %d, corrupted: %d\n%!" !short !bad;
  Gc.full_major ();
  let short2 = ref 0 in
  Array.iter (fun e -> match Obj.Ephemeron.get_key (Obj.magic e : Obj.Ephemeron.t) 0 with
    | Some k when Obj.tag k <> Obj.forward_tag -> incr short2 | _ -> ()) ephes;
  Printf.printf "after full_major short-circuited: %d\n%!" !short2;
  print_endline "full_major ok"
