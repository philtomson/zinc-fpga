(* Load a program on the machine and answer its host calls: the loop of
   bin/zinc.ml, over the byte link. [packets] is what `zinc image` writes (reset,
   code, data, registers, go) and [prims] its C call sites (pc, number of
   arguments, name). *)

open Link_io
open Link

let say s = Calls.write_out s
let hex w = Printf.sprintf "%08lx" w

let run ~packets ~prims =
  select 1;
  resync ();
  (match query 'P' 0 0l with
   | 0x5A494E43l -> ()
   | _ -> say "no ZINC\n"; exit 1);
  String.iter (fun ch -> send_byte (Char.code ch)) packets;
  let table = Hashtbl.create 256 in
  List.iter (fun (pc, nargs, name) -> Hashtbl.replace table pc (nargs, name)) prims;
  let calls = ref 0 in
  packet 'A' 0 0l;
  let lost = ref 0 in
  let rec loop () =
    match read_bytes 54 1200 with
    | s -> lost := 0; step s
    | exception Timeout when !lost < 5 ->
      (* The reply never came, or part of it: forget what is in the pipe and ask again;
         awaiting is harmless to repeat, and a pending call is answered at once. *)
      incr lost; resync (); packet 'A' 0 0l; loop ()
  and step s =
    let flags = u8 s 0 in
    if flags land 0x20 <> 0 then begin
      forget ();
      let pc = Int32.to_int (be32 s 2) and accu = be32 s 6 in
      let sp = Int32.to_int (be32 s 26) and heap = Int32.to_int (be32 s 30) in
      let reserved = Int32.to_int (be32 s 34) in
      let nargs, name =
        try Hashtbl.find table pc with Not_found -> say "unknown host call pc\n"; exit 1 in
      let args =
        Array.init nargs (fun k ->
          if k = 0 then accu else if k <= 4 then be32 s (38 + (4 * (k - 1))) else peek (sp + k - 1)) in
      let c = { Calls.start = heap; heap; limit = heap + reserved; globals = be32 s 22 } in
      incr calls;
      if !Link_io.trace then say (Printf.sprintf "[%d] %s\n" !calls name);
      match Calls.run c name args with
      | Calls.Return v -> packet 'R' 5 (Int32.of_int c.heap); packet 'K' 0 v; packet 'A' 0 0l; loop ()
      | Calls.Raise v -> packet 'R' 5 (Int32.of_int c.heap); packet 'K' 1 v; packet 'A' 0 0l; loop ()
      | Calls.Exit code -> (code, s)
      | exception Calls.Need words ->
        packet 'K' 2 (Int32.of_int (max words (2 * reserved))); packet 'A' 0 0l; loop ()
      | exception Calls.Unsupported name ->
        say ("\n[host32] unsupported primitive " ^ name ^ "\n"); packet 'X' 0 0l; select 0; exit 1
    end else if flags land 1 = 0 then (-1, s)
    else (packet 'A' 0 0l; loop ())
  in
  let code, s = loop () in
  if code < 0 && u8 s 0 land 8 <> 0 then
    say ("Fatal error: exception " ^ Calls.format_exception ~globals:(be32 s 22) (be32 s 6) ^ "\n");
  say (Printf.sprintf "\n[host32] %d host calls, %s, steps %s cycles %s\n" !calls
         (if code >= 0 then "exit " ^ string_of_int code
          else if u8 s 0 land 2 <> 0 then "HALTED" else "NOT HALTED")
         (hex (be32 s 10)) (hex (be32 s 14)));
  select 0
