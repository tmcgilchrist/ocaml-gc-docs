(* ocaml-notes: GHC-style source Notes for the OCaml tree, plus a checker
   and renderer for documents that link into the source.

   See README.md in this directory for the conventions. In brief:

   - A Note is *defined* by a comment line whose first token is
     "Note [Title]", followed either by a line starting with "~~~"
     (the GHC convention) or immediately by a colon (the convention
     already used in runtime/memory.c).
   - Every other occurrence of "Note [Title]" is a *reference*; a title
     may be split across a line break.

   This is a port of GHC's linters/lint-notes, extended with:
   - duplicate-definition detection,
   - an "expected broken references" baseline (as GHC's check.sh),
   - etags output, so editors can jump from a reference to its Note,
   - link resolution for Markdown documents (src:, sym:, note: links and
     bare "Note [Title]" text), pinned to the commit of the source tree. *)

(* ------------------------------------------------------------------ *)
(* Utilities *)

let read_file path =
  try Some (In_channel.with_open_bin path In_channel.input_all)
  with Sys_error _ -> None

let write_file path s =
  Out_channel.with_open_bin path (fun oc -> Out_channel.output_string oc s)

let rec mkdir_p d =
  if d <> "" && d <> "." && d <> "/" && not (Sys.file_exists d) then begin
    mkdir_p (Filename.dirname d);
    Sys.mkdir d 0o755
  end

let split_lines s =
  let l = String.split_on_char '\n' s in
  (* drop the empty string after a trailing newline *)
  match List.rev l with "" :: r -> List.rev r | _ -> l

let starts_with ~prefix s =
  String.length s >= String.length prefix
  && String.sub s 0 (String.length prefix) = prefix

let ends_with ~suffix s =
  let n = String.length s and k = String.length suffix in
  n >= k && String.sub s (n - k) k = suffix

(* Index of [sub] in [s] at or after [from]. *)
let find_sub ?(from = 0) s sub =
  let n = String.length s and k = String.length sub in
  let rec matches i j = j >= k || (String.unsafe_get s (i + j) = String.unsafe_get sub j && matches i (j + 1)) in
  let rec go i =
    if i + k > n then None
    else if String.unsafe_get s i = String.unsafe_get sub 0 && matches i 1 then Some i
    else go (i + 1)
  in
  if k = 0 then Some from else go (max 0 from)

let is_space c = c = ' ' || c = '\t' || c = '\r'
let is_ident c =
  (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
  || c = '_' || c = '\''

let trim = String.trim

(* Collapse runs of whitespace into a single space. *)
let normalize s =
  let b = Buffer.create (String.length s) in
  let pending = ref false in
  String.iter
    (fun c ->
      if is_space c || c = '\n' then pending := true
      else begin
        if !pending && Buffer.length b > 0 then Buffer.add_char b ' ';
        pending := false;
        Buffer.add_char b c
      end)
    s;
  Buffer.contents b

(* Strip leading whitespace and one comment leader ( "(*" "/*" "*" "//"
   "#" ">" "--" ";;" ) and the whitespace after it. Returns the rest and
   the column at which it starts. *)
let strip_leader l =
  let n = String.length l in
  let i = ref 0 in
  let skip_ws () = while !i < n && is_space l.[!i] do incr i done in
  skip_ws ();
  let at p =
    let k = String.length p in
    !i + k <= n && String.sub l !i k = p
  in
  if at "(*" || at "/*" || at "//" || at "--" || at ";;" then i := !i + 2
  else if at "*)" || at "*/" then ()
  else if at "*" || at "#" || at ">" then incr i;
  skip_ws ();
  (String.sub l !i (n - !i), !i)

let levenshtein a b =
  let m = String.length a and n = String.length b in
  let d = Array.make_matrix (m + 1) (n + 1) 0 in
  for i = 0 to m do d.(i).(0) <- i done;
  for j = 0 to n do d.(0).(j) <- j done;
  for i = 1 to m do
    for j = 1 to n do
      let c = if a.[i - 1] = b.[j - 1] then 0 else 1 in
      d.(i).(j) <-
        min (min (d.(i - 1).(j) + 1) (d.(i).(j - 1) + 1)) (d.(i - 1).(j - 1) + c)
    done
  done;
  d.(m).(n)

(* Run a command, returning its stdout if it succeeds; stderr is discarded. *)
let run_lines cmd args =
  let devnull = Unix.openfile "/dev/null" [ Unix.O_WRONLY ] 0 in
  let r, w = Unix.pipe ~cloexec:true () in
  let pid =
    Unix.create_process cmd (Array.of_list (cmd :: args)) Unix.stdin w devnull
  in
  Unix.close w;
  Unix.close devnull;
  let ic = Unix.in_channel_of_descr r in
  let s = In_channel.input_all ic in
  close_in ic;
  match Unix.waitpid [] pid with
  | _, Unix.WEXITED 0 -> Some s
  | _ -> None

(* ------------------------------------------------------------------ *)
(* Notes database *)

type loc = { file : string; line : int; col : int }

type style = Rule | Colon

type def = { d_name : string; d_loc : loc; d_style : style }

type nref = { r_name : string; r_loc : loc }

let show_loc l = Printf.sprintf "%s:%d:%d:" l.file l.line l.col
let show_name n = "Note [" ^ n ^ "]"
let show_def d = Printf.sprintf "def    %s     %s" (show_loc d.d_loc) (show_name d.d_name)
let show_ref r = Printf.sprintf "ref    %s     %s" (show_loc r.r_loc) (show_name r.r_name)

let note_open = "Note ["

(* Markdown files: ignore Note-like text inside code spans and fenced
   code blocks, so that a document can talk *about* the syntax. *)
let is_markdown f = Filename.check_suffix f ".md"

(* Replace the contents of backtick code spans with spaces (keeping
   column positions). *)
let blank_code_spans l =
  let b = Bytes.of_string l in
  let n = Bytes.length b in
  let i = ref 0 in
  while !i < n do
    if Bytes.get b !i = '\x60' then begin
      let j = ref (!i + 1) in
      while !j < n && Bytes.get b !j <> '\x60' do incr j done;
      if !j < n then begin
        for k = !i to !j do Bytes.set b k ' ' done;
        i := !j + 1
      end
      else i := n
    end
    else incr i
  done;
  Bytes.to_string b

let scan_text ~file text : def list * nref list =
  let lines = Array.of_list (split_lines text) in
  let md = is_markdown file in
  if md then begin
    let in_fence = ref false in
    Array.iteri
      (fun i l ->
        let t = trim l in
        if starts_with ~prefix:"\x60\x60\x60" t || starts_with ~prefix:"~~~~" t && false
        then begin
          in_fence := not !in_fence;
          lines.(i) <- ""
        end
        else if !in_fence then lines.(i) <- ""
        else lines.(i) <- blank_code_spans l)
      lines
  end;
  let nlines = Array.length lines in
  let defs = ref [] and refs = ref [] in
  for i = 0 to nlines - 1 do
    let l = lines.(i) in
    let next = if i + 1 < nlines then Some lines.(i + 1) else None in
    let stripped, scol = strip_leader l in
    let rec occurrences from =
      match find_sub ~from l note_open with
      | None -> ()
      | Some c ->
          let start = c + String.length note_open in
          let rest = String.sub l start (String.length l - start) in
          let joined, spans =
            match String.index_opt rest ']' with
            | Some _ -> (rest, false)
            | None -> (
                match next with
                | Some nl -> (rest ^ " " ^ fst (strip_leader nl), true)
                | None -> (rest, false))
          in
          (match String.index_opt joined ']' with
          | None -> ()
          | Some k ->
              let raw = String.sub joined 0 k in
              let name = normalize raw in
              let plausible =
                name <> "" && String.length name <= 160
                && not (String.contains name '[')
                && name <> "..." && name <> "Title" && name <> "%s"
              in
              if plausible then begin
                let loc = { file; line = i + 1; col = c } in
                let after = String.sub joined (k + 1) (String.length joined - k - 1) in
                let first_token = c = scol && starts_with ~prefix:note_open stripped in
                (* GHC's rule: a "~~~" underline starting in the column of
                   "Note [" on the next line. We also accept an underline
                   after a comment leader, e.g. " * ~~~~" under "/* Note". *)
                let rule =
                  match next with
                  | Some nl ->
                      (String.length nl >= c + 3 && String.sub nl c 3 = "~~~")
                      || (first_token && starts_with ~prefix:"~~~" (fst (strip_leader nl)))
                  | None -> false
                in
                if (not spans) && rule then
                  defs := { d_name = name; d_loc = loc; d_style = Rule } :: !defs
                else if first_token && (not spans) && starts_with ~prefix:":" after
                then defs := { d_name = name; d_loc = loc; d_style = Colon } :: !defs
                else refs := { r_name = name; r_loc = loc } :: !refs
              end);
          occurrences (c + 1)
    in
    occurrences 0
  done;
  (List.rev !defs, List.rev !refs)

type db = {
  defs : def list;  (* in file order *)
  refs : nref list;
  by_name : (string, def list) Hashtbl.t;
}

let make_db defs refs =
  let by_name = Hashtbl.create 64 in
  List.iter
    (fun d ->
      let prev = Option.value ~default:[] (Hashtbl.find_opt by_name d.d_name) in
      Hashtbl.replace by_name d.d_name (prev @ [ d ]))
    defs;
  { defs; refs; by_name }

(* ------------------------------------------------------------------ *)
(* File selection *)

let source_exts =
  [ ".c"; ".h"; ".ml"; ".mli"; ".mlp"; ".S"; ".asm"; ".tbl"; ".in"; ".md";
    ".adoc"; ".mll"; ".mly"; ".txt" ]

let _ = source_exts

(* Like GHC's lint-notes, scan every tracked file; skip obvious binaries
   (files containing NUL bytes are skipped later as well). *)
let binary_exts =
  [ ".png"; ".jpg"; ".gif"; ".pdf"; ".ico"; ".gz"; ".zip"; ".tar"; ".o"; ".a";
    ".so"; ".dll"; ".exe"; ".cm"; ".cmi"; ".cmo"; ".cmx"; ".bc" ]

let git_files root paths =
  match run_lines "git" ([ "-C"; root; "ls-files"; "--" ] @ paths) with
  | Some s ->
      split_lines s
      |> List.filter (fun f -> f <> "" && not (List.exists (Filename.check_suffix f) binary_exts))
  | None -> failwith ("git ls-files failed in " ^ root)

let rec walk_dir root rel acc =
  let dir = if rel = "" then root else Filename.concat root rel in
  Array.fold_left
    (fun acc e ->
      let r = if rel = "" then e else Filename.concat rel e in
      let p = Filename.concat root r in
      if String.length e > 0 && e.[0] = '.' then acc
      else if Sys.is_directory p then walk_dir root r acc
      else r :: acc)
    acc
    (try Sys.readdir dir with Sys_error _ -> [||])

(* A file set: a root directory and paths relative to it. *)
type fileset = { root : string; files : string list; label : string }
(* [label] is prepended to file names when printing, e.g. "doc/". *)

let display fs f = if fs.label = "" then f else Filename.concat fs.label f

let scan_fileset fs =
  let defs = ref [] and refs = ref [] in
  List.iter
    (fun f ->
      match read_file (Filename.concat fs.root f) with
      | None -> ()
      | Some text ->
          if String.length text > 0 && not (String.contains text '\000') then begin
            let d, r = scan_text ~file:(display fs f) text in
            defs := List.rev_append d !defs;
            refs := List.rev_append r !refs
          end)
    (List.sort compare fs.files);
  (List.rev !defs, List.rev !refs)

(* ------------------------------------------------------------------ *)
(* Queries *)

let broken db =
  List.filter (fun r -> not (Hashtbl.mem db.by_name r.r_name)) db.refs

let suggest db name =
  List.fold_left
    (fun best d ->
      let s = levenshtein name d.d_name in
      match best with
      | Some (bs, _) when bs <= s -> best
      | _ -> Some (s, d))
    None db.defs
  |> Option.map snd

let unreferenced db =
  let used = Hashtbl.create 64 in
  List.iter (fun r -> Hashtbl.replace used r.r_name ()) db.refs;
  List.filter (fun d -> not (Hashtbl.mem used d.d_name)) db.defs

let duplicates db =
  Hashtbl.fold (fun _ ds acc -> if List.length ds > 1 then ds :: acc else acc) db.by_name []
  |> List.sort compare

(* ------------------------------------------------------------------ *)
(* etags *)

let etags fs db =
  let by_file = Hashtbl.create 16 in
  List.iter
    (fun d ->
      let prev = Option.value ~default:[] (Hashtbl.find_opt by_file d.d_loc.file) in
      Hashtbl.replace by_file d.d_loc.file (d :: prev))
    db.defs;
  let out = Buffer.create 4096 in
  let files = Hashtbl.fold (fun f _ acc -> f :: acc) by_file [] |> List.sort compare in
  List.iter
    (fun f ->
      let ds = List.rev (Hashtbl.find by_file f) in
      let rel = if fs.label = "" then f else f in
      let text = Option.value ~default:"" (read_file (Filename.concat fs.root rel)) in
      let lines = Array.of_list (split_lines text) in
      let offsets = Array.make (Array.length lines + 1) 0 in
      Array.iteri (fun i l -> offsets.(i + 1) <- offsets.(i) + String.length l + 1) lines;
      let body = Buffer.create 256 in
      List.iter
        (fun d ->
          let i = d.d_loc.line - 1 in
          let l = if i < Array.length lines then lines.(i) else "" in
          let pattern = String.sub l 0 (min (String.length l) (d.d_loc.col + String.length (show_name d.d_name))) in
          Printf.bprintf body "%s\x7f%s\x01%d,%d\n" pattern (show_name d.d_name) d.d_loc.line offsets.(i))
        ds;
      Printf.bprintf out "\x0c\n%s,%d\n%s" f (Buffer.length body) (Buffer.contents body))
    files;
  Buffer.contents out

(* ------------------------------------------------------------------ *)
(* Symbol resolution for documents *)

type src = {
  src_root : string;
  src_files : string list;
  cache : (string, string array option) Hashtbl.t;
}

let src_lines src f =
  match Hashtbl.find_opt src.cache f with
  | Some x -> x
  | None ->
      let x =
        Option.map (fun t -> Array.of_list (split_lines t))
          (read_file (Filename.concat src.src_root f))
      in
      Hashtbl.replace src.cache f x;
      x

(* Is [name] present as a whole word in [l] at position [i]? *)
let word_at l i name =
  let n = String.length l and k = String.length name in
  i + k <= n
  && String.sub l i k = name
  && (i = 0 || not (is_ident l.[i - 1]))
  && (i + k = n || not (is_ident l.[i + k]))

let word_positions l name =
  let rec go from acc =
    match find_sub ~from l name with
    | None -> List.rev acc
    | Some i -> go (i + 1) (if word_at l i name then i :: acc else acc)
  in
  go 0 []

let c_like f =
  List.exists (Filename.check_suffix f) [ ".c"; ".h"; ".S"; ".tbl"; ".in" ]
let ml_like f = List.exists (Filename.check_suffix f) [ ".ml"; ".mli"; ".mlp" ]

(* Score how much line [i] of [lines] looks like the definition of [name].
   0 means "not a definition". *)
let def_score f (lines : string array) i name =
  let l = lines.(i) in
  match word_positions l name with
  | [] -> 0
  | p :: _ ->
      let t = trim l in
      let col0 = String.length l > 0 && not (is_space l.[0]) in
      let before = String.sub l 0 p in
      let after = String.sub l (p + String.length name) (String.length l - p - String.length name) in
      let after_t = trim after in
      if c_like f then begin
        let is_comment =
          starts_with ~prefix:"/*" t || starts_with ~prefix:"*" t || starts_with ~prefix:"//" t
        in
        if is_comment then 0
        else if (starts_with ~prefix:"#define" t || starts_with ~prefix:"# define" t)
                && trim (List.nth (String.split_on_char ' ' (trim (String.sub t 1 (String.length t - 1)))) 0) = "define"
                && (let rest = trim (String.sub t (String.index t 'e' + 6) (String.length t - String.index t 'e' - 6)) in
                    starts_with ~prefix:name rest)
        then 100
        else if col0
                && (starts_with ~prefix:"(" after_t
                    || (after_t = "" && i + 1 < Array.length lines
                        && starts_with ~prefix:"(" (trim lines.(i + 1))))
                && not (String.contains before '(')
                && not (String.contains before '=')
        then begin
          (* function definition or prototype: look ahead for '{' vs ';' *)
          let rec look j depth_s =
            if j >= Array.length lines || j > i + 30 then 0
            else
              let s = if j = i then after else lines.(j) in
              let ib = String.index_opt s '{' and is = String.index_opt s ';' in
              match (ib, is) with
              | Some b, Some s' -> if b < s' then 95 else 0
              | Some _, None -> 95
              | None, Some _ -> ignore depth_s; 0
              | None, None -> look (j + 1) depth_s
          in
          look i 0
        end
        else if (starts_with ~prefix:"struct" t || starts_with ~prefix:"enum" t
                 || starts_with ~prefix:"union" t || starts_with ~prefix:"typedef struct" t)
                && (after_t = "{" || after_t = "" || starts_with ~prefix:"{" after_t)
        then 90
        else if starts_with ~prefix:"}" t && (starts_with ~prefix:";" after_t) then 85
        else if col0 && (starts_with ~prefix:("struct " ^ name) t || starts_with ~prefix:("union " ^ name) t)
                && not (String.contains before '(')
        then 70 (* e.g. "struct caml_ref_table CAML_TABLE_STRUCT(value * );" *)
        else if starts_with ~prefix:"typedef" t && starts_with ~prefix:";" after_t then 85
        else if starts_with ~prefix:"DOMAIN_STATE" t then 80
        else if col0 && not (String.contains before '(')
                && (starts_with ~prefix:"=" after_t || starts_with ~prefix:";" after_t
                    || starts_with ~prefix:"[" after_t)
                && not (starts_with ~prefix:"extern" t || starts_with ~prefix:"CAMLextern" t)
        then 75
        else if (not col0)
                && String.for_all (fun c -> is_ident c || c = ' ' || c = '*' || c = '\t') before
                && (starts_with ~prefix:"," after_t || starts_with ~prefix:";" after_t
                    || starts_with ~prefix:"=" after_t || starts_with ~prefix:"[" after_t
                    || after_t = "" || starts_with ~prefix:"/*" after_t)
        then 40
        else 0
      end
      else if ml_like f then begin
        let kw =
          [ "let "; "let rec "; "and "; "external "; "type "; "val "; "module "; "exception " ]
        in
        if List.exists (fun k -> trim before = trim k || ends_with ~suffix:(" " ^ trim k) (" " ^ trim before)) kw
        then (if col0 then 70 else 50)
        else 0
      end
      else 0

type resolved = { file_ : string; line_ : int option }

(* Where an unqualified sym:NAME is looked for. Qualify the link
   (sym:PATH:NAME) to point elsewhere. *)
let unqualified_sym_dirs = [ "runtime/"; "stdlib/"; "otherlibs/"; "asmcomp/" ]

let text_cache : (string, string option) Hashtbl.t = Hashtbl.create 64

let src_text src f =
  match Hashtbl.find_opt text_cache f with
  | Some x -> x
  | None ->
      let x = read_file (Filename.concat src.src_root f) in
      Hashtbl.replace text_cache f x;
      x

let resolve_symbol src ?file name =
  let candidates =
    match file with
    | Some f -> [ f ]
    | None ->
        List.filter
          (fun f ->
            (c_like f || ml_like f)
            && List.exists (fun p -> starts_with ~prefix:p f) unqualified_sym_dirs)
          src.src_files
  in
  let candidates =
    List.filter
      (fun f ->
        match src_text src f with Some t -> find_sub t name <> None | None -> false)
      candidates
  in
  let best = ref None in
  List.iter
    (fun f ->
      match src_lines src f with
      | None -> ()
      | Some lines ->
          Array.iteri
            (fun i _ ->
              let s = def_score f lines i name in
              if s > 0 then begin
                (* prefer .c over .h for equal scores *)
                let s =
                  (s * 10)
                  + if Filename.check_suffix f ".c" || Filename.check_suffix f ".h" then 2
                    else if Filename.check_suffix f ".tbl" then 1 else 0
                in
                match !best with
                | Some (bs, _, _) when bs >= s -> ()
                | _ -> best := Some (s, f, i + 1)
              end)
            lines)
    candidates;
  Option.map (fun (_, f, l) -> { file_ = f; line_ = Some l }) !best

let resolve_text src f needle =
  match src_lines src f with
  | None -> None
  | Some lines ->
      let r = ref None in
      Array.iteri
        (fun i l -> if !r = None && find_sub l needle <> None then r := Some (i + 1))
        lines;
      Option.map (fun l -> { file_ = f; line_ = Some l }) !r

(* ------------------------------------------------------------------ *)
(* Documents *)

type ctx = {
  src : src;
  db : db;  (* Notes from the source tree only *)
  url_base : string;  (* e.g. https://github.com/ocaml/ocaml/blob/<sha> *)
  commit : string;
}

(* Files with uncommitted changes. Links into them carry working-tree line
   numbers, which may not match the pinned commit; we warn about them. *)
let dirty_files : (string, unit) Hashtbl.t = Hashtbl.create 16
let dirty_hits : (string, int) Hashtbl.t = Hashtbl.create 16

let load_dirty root =
  match run_lines "git" [ "-C"; root; "diff"; "--name-only"; "HEAD" ] with
  | Some s -> List.iter (fun f -> if f <> "" then Hashtbl.replace dirty_files f ()) (split_lines s)
  | None -> ()

let url ctx r =
  if r.line_ <> None && Hashtbl.mem dirty_files r.file_ then
    Hashtbl.replace dirty_hits r.file_
      (1 + Option.value ~default:0 (Hashtbl.find_opt dirty_hits r.file_));
  let anchor = match r.line_ with Some l -> Printf.sprintf "#L%d" l | None -> "" in
  ctx.url_base ^ "/" ^ r.file_ ^ anchor

let percent_decode s =
  let b = Buffer.create (String.length s) in
  let i = ref 0 in
  while !i < String.length s do
    (if s.[!i] = '%' && !i + 2 < String.length s then begin
       (match int_of_string_opt ("0x" ^ String.sub s (!i + 1) 2) with
       | Some c -> Buffer.add_char b (Char.chr c)
       | None -> Buffer.add_char b '%');
       i := !i + 2
     end
     else Buffer.add_char b s.[!i]);
    incr i
  done;
  Buffer.contents b

(* Resolve a link target of the form
     src:PATH            a file or directory in the source tree
     src:PATH#L123       discouraged (line numbers drift) but allowed
     src:PATH#text=STR   first line of PATH containing STR
     sym:NAME            definition of NAME anywhere in the tree
     sym:PATH:NAME       definition of NAME in PATH
     note:TITLE          definition of Note [TITLE]  *)
let resolve ctx target : (resolved, string) result =
  let target = percent_decode target in
  let exists f = Sys.file_exists (Filename.concat ctx.src.src_root f) in
  if starts_with ~prefix:"src:" target then begin
    let t = String.sub target 4 (String.length target - 4) in
    let path, frag =
      match String.index_opt t '#' with
      | Some i -> (String.sub t 0 i, Some (String.sub t (i + 1) (String.length t - i - 1)))
      | None -> (t, None)
    in
    if not (exists path) then Error ("no such file: " ^ path)
    else
      match frag with
      | None -> Ok { file_ = path; line_ = None }
      | Some f when starts_with ~prefix:"L" f -> (
          match int_of_string_opt (String.sub f 1 (String.length f - 1)) with
          | Some l -> Ok { file_ = path; line_ = Some l }
          | None -> Error ("bad line anchor: " ^ f))
      | Some f when starts_with ~prefix:"text=" f -> (
          let needle = String.sub f 5 (String.length f - 5) in
          match resolve_text ctx.src path needle with
          | Some r -> Ok r
          | None -> Error (Printf.sprintf "text %S not found in %s" needle path))
      | Some f -> Error ("bad fragment: " ^ f)
  end
  else if starts_with ~prefix:"sym:" target then begin
    let t = String.sub target 4 (String.length target - 4) in
    let file, name =
      match String.rindex_opt t ':' with
      | Some i -> (Some (String.sub t 0 i), String.sub t (i + 1) (String.length t - i - 1))
      | None -> (None, t)
    in
    match file with
    | Some f when not (exists f) -> Error ("no such file: " ^ f)
    | _ -> (
        match resolve_symbol ctx.src ?file name with
        | Some r -> Ok r
        | None ->
            Error
              (Printf.sprintf "no definition of %s found%s" name
                 (match file with Some f -> " in " ^ f | None -> "")))
  end
  else if starts_with ~prefix:"note:" target then begin
    let name = normalize (String.sub target 5 (String.length target - 5)) in
    match Hashtbl.find_opt ctx.db.by_name name with
    | Some (d :: _) -> Ok { file_ = d.d_loc.file; line_ = Some d.d_loc.line }
    | _ -> Error ("no definition of " ^ show_name name)
  end
  else Error ("unknown link scheme: " ^ target)

let is_our_scheme t =
  starts_with ~prefix:"src:" t || starts_with ~prefix:"sym:" t || starts_with ~prefix:"note:" t

(* Process one Markdown file. Rewrites our links into URLs, links bare
   "Note [X]" text to its definition, and substitutes {{commit}} and
   friends. Returns the new text and a list of errors (line, message). *)
let process_markdown ctx ~subst text =
  let errors = ref [] in
  let lines = split_lines text in
  let in_fence = ref false in
  let out = Buffer.create (String.length text + 1024) in
  List.iteri
    (fun lineno l ->
      let t = trim l in
      if starts_with ~prefix:"\x60\x60\x60" t then begin
        in_fence := not !in_fence;
        Buffer.add_string out l
      end
      else if !in_fence then Buffer.add_string out l
      else begin
        let l = subst l in
        let n = String.length l in
        let i = ref 0 in
        (* Inside a link's text we must not auto-link Notes again. *)
        let link_depth = ref 0 in
        while !i < n do
          let c = l.[!i] in
          if c = '\x60' then begin
            (* copy code span verbatim *)
            let j = match String.index_from_opt l (!i + 1) '\x60' with Some j -> j | None -> n - 1 in
            Buffer.add_string out (String.sub l !i (j - !i + 1));
            i := j + 1
          end
          else if c = ']' && !i + 1 < n && l.[!i + 1] = '(' then begin
            (* end of link text: look at the destination *)
            match String.index_from_opt l (!i + 2) ')' with
            | Some j ->
                let dest = String.sub l (!i + 2) (j - !i - 2) in
                if is_our_scheme dest then begin
                  (match resolve ctx dest with
                  | Ok r -> Buffer.add_string out ("](" ^ url ctx r ^ ")")
                  | Error e ->
                      errors := (lineno + 1, e) :: !errors;
                      Buffer.add_string out ("](" ^ dest ^ ")"));
                  i := j + 1
                end
                else begin
                  Buffer.add_string out (String.sub l !i (j - !i + 1));
                  i := j + 1
                end;
                link_depth := max 0 (!link_depth - 1)
            | None ->
                Buffer.add_char out c;
                incr i
          end
          else if c = '[' && (!i = 0 || l.[!i - 1] <> ' ' || true)
                  && not (!i >= 5 && String.sub l (!i - 5) 5 = "Note ") then begin
            (* a '[' that does not belong to "Note [" may open link text *)
            incr link_depth;
            Buffer.add_char out c;
            incr i
          end
          else if c = 'N' && word_at l !i "Note"
                  && !i + 6 <= n && String.sub l !i 6 = note_open then begin
            match String.index_from_opt l (!i + 6) ']' with
            | Some j ->
                let name = normalize (String.sub l (!i + 6) (j - !i - 6)) in
                let whole = String.sub l !i (j - !i + 1) in
                let already_linked = !i > 0 && l.[!i - 1] = '[' in
                if already_linked || !link_depth > 0 then Buffer.add_string out whole
                else begin
                  match Hashtbl.find_opt ctx.db.by_name name with
                  | Some (d :: _) ->
                      Printf.bprintf out "[%s](%s)" whole
                        (url ctx { file_ = d.d_loc.file; line_ = Some d.d_loc.line })
                  | _ ->
                      errors := (lineno + 1, "no definition of " ^ show_name name) :: !errors;
                      Buffer.add_string out whole
                end;
                i := j + 1
            | None ->
                Buffer.add_char out c;
                incr i
          end
          else begin
            Buffer.add_char out c;
            incr i
          end
        done
      end;
      Buffer.add_char out '\n')
    lines;
  (Buffer.contents out, List.rev !errors)

(* Table of all Notes in the source, for the generated index chapter. *)
let notes_index ctx ~doc_refs =
  let b = Buffer.create 4096 in
  Buffer.add_string b "| Note | Defined in | References in source | Cited in this document |\n";
  Buffer.add_string b "|------|------------|---------------------:|------------------------|\n";
  let count name = List.length (List.filter (fun r -> r.r_name = name) ctx.db.refs) in
  let defs = List.sort (fun a b -> compare (String.lowercase_ascii a.d_name) (String.lowercase_ascii b.d_name)) ctx.db.defs in
  List.iter
    (fun d ->
      let u = url ctx { file_ = d.d_loc.file; line_ = Some d.d_loc.line } in
      let cited =
        List.filter (fun r -> r.r_name = d.d_name) doc_refs
        |> List.map (fun r -> Filename.basename r.r_loc.file)
        |> List.sort_uniq compare
        |> List.map (fun f -> Printf.sprintf "[%s](%s)" (Filename.remove_extension f) f)
        |> String.concat ", "
      in
      Printf.bprintf b "| [%s](%s) | %s:%d | %d | %s |\n"
        (String.concat "\\[" (String.split_on_char '[' (show_name d.d_name)) |> fun s -> String.concat "\\]" (String.split_on_char ']' s))
        u d.d_loc.file d.d_loc.line (count d.d_name) cited)
    defs;
  Buffer.contents b

(* ------------------------------------------------------------------ *)
(* Command line *)

let usage =
  {|usage: ocaml-notes [OPTIONS] MODE

Modes over the source tree (as GHC's lint-notes):
  dump                 all Note definitions and references
  defs                 all Note definitions
  refs                 all Note references
  unreferenced         definitions that nothing refers to
  broken-refs          references to Notes that are not defined
  broken-refs-suggest  ... each followed by the closest definition
  duplicates           Notes defined more than once
  check                fail on duplicates, or on broken references not
                       listed in the --expected file (use --accept to
                       update that file)
  tags                 write an etags file (default TAGS) for Note
                       definitions

Modes over a document directory (--doc):
  doc-check            verify every src:/sym:/note: link and every
                       "Note [X]" mentioned in the document
  doc-render           write the document to --out with links resolved
                       to URLs pinned at the source tree's commit

Options:|}

let () =
  let root = ref "." in
  let paths = ref [] in
  let doc = ref "" in
  let out = ref "" in
  let expected = ref "" in
  let accept = ref false in
  let with_doc = ref false in
  let tags_out = ref "TAGS" in
  let url_base = ref "" in
  let repo = ref "ocaml/ocaml" in
  let commit = ref "" in
  let mode = ref "" in
  let spec =
    [ ("--root", Arg.Set_string root, "DIR  source tree (a git checkout; default .)");
      ("--path", Arg.String (fun p -> paths := !paths @ [ p ]),
       "P  restrict the scan to path P of the tree (repeatable)");
      ("--doc", Arg.Set_string doc, "DIR  document directory (Markdown)");
      ("--with-doc", Arg.Set with_doc,
       " also count references made by the --doc document (for unreferenced/broken-refs)");
      ("--out", Arg.Set_string out, "DIR  output directory for doc-render");
      ("--expected", Arg.Set_string expected, "FILE  baseline of known broken references");
      ("--accept", Arg.Set accept, " with check: rewrite the --expected baseline");
      ("--tags", Arg.Set_string tags_out, "FILE  output of the tags mode");
      ("--url-base", Arg.Set_string url_base,
       "URL  link prefix (default https://github.com/REPO/blob/COMMIT)");
      ("--repo", Arg.Set_string repo,
       "OWNER/NAME  GitHub repository holding the pinned commit (default ocaml/ocaml)");
      ("--commit", Arg.Set_string commit, "SHA  commit to pin links to (default: HEAD of --root)") ]
  in
  Arg.parse (Arg.align spec) (fun m -> mode := m) usage;
  if !mode = "" then (Arg.usage (Arg.align spec) usage; exit 2);
  let src_files = git_files !root !paths in
  let src_fs = { root = !root; files = src_files; label = "" } in
  let sdefs, srefs = scan_fileset src_fs in
  let doc_fs () =
    if !doc = "" then (prerr_endline "--doc DIR is required"; exit 2);
    let files = walk_dir !doc "" [] |> List.filter is_markdown in
    { root = !doc; files; label = Filename.basename !doc }
  in
  let ddefs, drefs =
    if !with_doc || starts_with ~prefix:"doc-" !mode then scan_fileset (doc_fs ()) else ([], [])
  in
  let db_src = make_db sdefs srefs in
  let db = if !with_doc then make_db (sdefs @ ddefs) (srefs @ drefs) else db_src in
  let pr = List.iter print_endline in
  let commit () =
    if !commit <> "" then !commit
    else
      match run_lines "git" [ "-C"; !root; "rev-parse"; "HEAD" ] with
      | Some s -> trim s
      | None -> "HEAD"
  in
  match !mode with
  | "dump" -> pr (List.map show_ref db.refs); pr (List.map show_def db.defs)
  | "defs" -> pr (List.map show_def db.defs)
  | "refs" -> pr (List.map show_ref db.refs)
  | "unreferenced" -> pr (List.map show_def (unreferenced db))
  | "broken-refs" ->
      print_endline "Broken note references (target note not found!):";
      pr (List.map show_ref (broken db))
  | "broken-refs-suggest" ->
      List.iter
        (fun r ->
          print_endline (show_ref r);
          match suggest db r.r_name with
          | Some d -> print_endline ("  >" ^ show_def d)
          | None -> ())
        (broken db)
  | "duplicates" ->
      List.iter (fun ds -> pr (List.map show_def ds); print_endline "") (duplicates db)
  | "check" ->
      let dups = duplicates db in
      List.iter (fun ds -> prerr_endline "duplicate definition:"; List.iter (fun d -> prerr_endline ("  " ^ show_def d)) ds) dups;
      (* As GHC's check.sh: compare without line/column numbers so the
         baseline does not churn when code moves. *)
      let now =
        broken db
        |> List.map (fun r -> Printf.sprintf "ref    %s:     %s" r.r_loc.file (show_name r.r_name))
        |> List.sort_uniq compare
      in
      let base =
        if !expected = "" then []
        else match read_file !expected with
          | Some s -> split_lines s |> List.filter (fun l -> trim l <> "")
          | None -> []
      in
      let added = List.filter (fun l -> not (List.mem l base)) now in
      let fixed = List.filter (fun l -> not (List.mem l now)) base in
      if !accept && !expected <> "" then begin
        write_file !expected (String.concat "\n" now ^ if now = [] then "" else "\n");
        Printf.printf "Accepted %d broken note reference(s) into %s\n" (List.length now) !expected;
        exit (if dups = [] then 0 else 1)
      end;
      List.iter (fun l -> print_endline ("+ " ^ l)) added;
      List.iter (fun l -> print_endline ("- " ^ l ^ "   (now fixed: remove from baseline)")) fixed;
      Printf.printf "%d Note definitions, %d references, %d broken (%d new), %d duplicated\n"
        (List.length db.defs) (List.length db.refs) (List.length now) (List.length added)
        (List.length dups);
      if added <> [] || dups <> [] then exit 1
  | "tags" ->
      write_file !tags_out (etags src_fs db_src);
      Printf.printf "wrote %d Note tags to %s\n" (List.length db_src.defs) !tags_out
  | "doc-check" | "doc-render" ->
      let fs = doc_fs () in
      let sha = commit () in
      let ub = if !url_base <> "" then !url_base else "https://github.com/" ^ !repo ^ "/blob/" ^ sha in
      let src = { src_root = !root; src_files = src_files; cache = Hashtbl.create 64 } in
      let ctx = { src; db = db_src; url_base = ub; commit = sha } in
      load_dirty !root;
      let date =
        match run_lines "git" [ "-C"; !root; "show"; "-s"; "--format=%cs"; sha ] with
        | Some s -> trim s | None -> "" in
      let version =
        match read_file (Filename.concat !root "VERSION") with
        | Some s -> trim (List.hd (split_lines s)) | None -> "" in
      let subst l =
        let rep k v l =
          let k = "{{" ^ k ^ "}}" in
          let rec go l =
            match find_sub l k with
            | None -> l
            | Some i -> go (String.sub l 0 i ^ v ^ String.sub l (i + String.length k) (String.length l - i - String.length k))
          in go l
        in
        l |> rep "commit" sha
          |> rep "commit-short" (String.sub sha 0 (min 10 (String.length sha)))
          |> rep "commit-date" date |> rep "ocaml-version" version
          |> rep "commit-url" ("https://github.com/" ^ !repo ^ "/tree/" ^ sha)
      in
      let nerr = ref 0 in
      if !mode = "doc-render" && !out = "" then (prerr_endline "--out DIR is required"; exit 2);
      List.iter
        (fun f ->
          let p = Filename.concat fs.root f in
          let text = Option.value ~default:"" (read_file p) in
          let text =
            match find_sub text "{{notes-index}}" with
            | None -> text
            | Some i ->
                String.sub text 0 i ^ notes_index ctx ~doc_refs:drefs
                ^ String.sub text (i + 15) (String.length text - i - 15)
          in
          let text', errs = process_markdown ctx ~subst text in
          List.iter (fun (l, e) -> incr nerr; Printf.eprintf "%s:%d: %s\n" (display fs f) l e) errs;
          if !mode = "doc-render" then begin
            let dst = Filename.concat !out f in
            mkdir_p (Filename.dirname dst);
            write_file dst text'
          end)
        (List.sort compare fs.files);
      if !mode = "doc-render" then begin
        (* copy non-Markdown assets *)
        List.iter
          (fun f ->
            if not (is_markdown f) then begin
              let dst = Filename.concat !out f in
              mkdir_p (Filename.dirname dst);
              Option.iter (write_file dst) (read_file (Filename.concat fs.root f))
            end)
          (walk_dir fs.root "" [])
      end;
      if Hashtbl.length dirty_hits > 0 then begin
        let files = Hashtbl.fold (fun f n acc -> (f, n) :: acc) dirty_hits [] |> List.sort compare in
        Printf.eprintf
          "warning: %d line-numbered link(s) point into %d file(s) with uncommitted changes;\n\
           \  their line numbers come from the working tree and may not match %s.\n\
           \  Commit the changes and pass --commit/--url-base (e.g. a fork) to make them exact:\n"
          (List.fold_left (fun a (_, n) -> a + n) 0 files) (List.length files)
          (String.sub sha 0 (min 10 (String.length sha)));
        List.iter (fun (f, n) -> Printf.eprintf "    %s (%d)\n" f n) files
      end;
      Printf.printf "%s: %d file(s), %d Note(s) in source, links pinned at %s, %d error(s)\n"
        !mode (List.length fs.files) (List.length db_src.defs)
        (String.sub sha 0 (min 10 (String.length sha))) !nerr;
      if !nerr > 0 then exit 1
  | m -> Printf.eprintf "unknown mode %s\n" m; Arg.usage (Arg.align spec) usage; exit 2
