(* The AE350 loads and runs a program on the machine and answers its host calls,
   in OCaml with int32 words (the counterpart of rt/linkrun.c). The packets and
   the table of C call sites are in Image_data, from `zinc image`. *)

open Link

let say s = Calls.write_out s
let hex w = Printf.sprintf "%08lx" w

let () =
  say "probe32\n";
  select 1;
  resync ();
  if peek 0 = 0l && false then ();
  (match query 'P' 0 0l with
   | 0x5A494E43l -> ()
   | _ -> say "no ZINC\n"; exit 1);
  let t0 = Sys.time () in
  ignore t0;
  String.iter (fun ch -> send_byte (Char.code ch)) Image_data.packets;
  let prims = Hashtbl.create 256 in
  List.iter (fun (pc, nargs, name) -> Hashtbl.replace prims pc (nargs, name)) Image_data.prims;
  let calls = ref 0 in
  packet 'A' 0 0l;
  let rec loop () =
    let s = read_bytes 54 1200 in
    let flags = u8 s 0 in
    if flags land 0x20 <> 0 then begin
      let pc = Int32.to_int (be32 s 2) and accu = be32 s 6 in
      let sp = Int32.to_int (be32 s 26) and heap = Int32.to_int (be32 s 30) in
      let reserved = Int32.to_int (be32 s 34) in
      let nargs, name =
        try Hashtbl.find prims pc with Not_found -> say "unknown host call pc\n"; exit 1 in
      let args =
        Array.init nargs (fun k ->
          if k = 0 then accu else if k <= 4 then be32 s (38 + (4 * (k - 1))) else peek (sp + k - 1)) in
      let c = { Calls.start = heap; heap; limit = heap + reserved } in
      incr calls;
      match Calls.run c name args with
      | Calls.Return v -> packet 'R' 5 (Int32.of_int c.heap); packet 'K' 0 v; packet 'A' 0 0l; loop ()
      | Calls.Exit code -> (code, s)
      | exception Calls.Need words ->
        packet 'K' 2 (Int32.of_int (max words (2 * reserved))); packet 'A' 0 0l; loop ()
      | exception Calls.Unsupported name -> say ("\n[probe32] unsupported primitive " ^ name ^ "\n"); exit 1
    end else if flags land 1 = 0 then (-1, s)
    else (packet 'A' 0 0l; loop ())
  in
  let code, s = loop () in
  say (Printf.sprintf "\n[probe32] %d host calls, %s, steps %s cycles %s\n" !calls
         (if code >= 0 then "exit " ^ string_of_int code
          else if u8 s 0 land 2 <> 0 then "HALTED" else "NOT HALTED")
         (hex (be32 s 10)) (hex (be32 s 14)));
  select 0
