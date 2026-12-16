(* Load a program on the machine and answer its host calls: the loop of
   bin/zinc.ml, over the byte link. [packets] is what `zinc image` writes (reset,
   code, data, registers, go) and [prims] its C call sites (pc, number of
   arguments, name). *)

open Link_io
open Link

let unit_value = Int32.logor (Int32.shift_left 0l 1) 1l
let say s = Calls.write_out s
let hex w = Printf.sprintf "%08lx" w

(* The link: select it, resync and ping the machine. *)
let start () =
  select 1;
  resync ();
  (match query 'P' 0 0l with
   | 0x5A494E43l -> ()
   | _ -> say "no ZINC\n"; exit 1)

(* Answer the program's host calls until it stops: its exit code, or -1 (it halted, or died
   with an uncaught exception, which is reported). [prims] are its C call sites (pc, number of
   arguments, name). *)
let serve ~prims () =
  let table = Hashtbl.create 256 in
  List.iter (fun (pc, nargs, name) -> Hashtbl.replace table pc (nargs, name)) prims;
  let add_sites () = List.iter (fun (pc, n, name) -> Hashtbl.replace table pc (n, name)) !Calls.new_sites; Calls.new_sites := [] in
  let calls = ref 0 in
  (* Where the time goes, summed in kilo-ticks (a 31-bit int would wrap at 2^30 ticks) of mcycle/2: waiting for the machine, fetching
     arguments, running the primitive, replying. *)
  let t_wait = ref 0 and t_args = ref 0 and t_run = ref 0 and t_reply = ref 0 in
  let per = Hashtbl.create 16 in
  let lap = ref (mcycle ()) in
  let tick bucket = let now = mcycle () in bucket := !bucket + (((now - !lap) land 0x3FFFFFFF) / 1000); lap := now in
  packet 'A' 0 0l;
  let lost = ref 0 in
  let rec loop () =
    match read_bytes 54 30000   (* a program may compute for a long time between calls *) with
    | s -> tick t_wait; lost := 0; step s
    | exception Timeout when !lost < 5 ->
      (* The reply never came, or part of it: forget what is in the pipe and ask again;
         awaiting is harmless to repeat, and a pending call is answered at once. *)
      incr lost; resync (); packet 'A' 0 0l; loop ()
  and step s =
    let flags = u8 s 0 in
    if flags land 0x20 <> 0 then begin
      forget ();
      Calls.Const.sync (Int32.to_int (be32 s 18));
      let pc = Int32.to_int (be32 s 2) and accu = be32 s 6 in
      let sp = Int32.to_int (be32 s 26) and heap = Int32.to_int (be32 s 30) in
      let reserved = Int32.to_int (be32 s 34) in
      let nargs, name =
        try Hashtbl.find table pc with Not_found -> say "unknown host call pc\n"; packet 'X' 0 0l; raise Exit in
      tick t_args;
      let args =
        Array.init nargs (fun k ->
          if k = 0 then accu else if k <= 4 then be32 s (38 + (4 * (k - 1))) else peek (sp + k - 1)) in
      let c = { Calls.start = heap; heap; limit = heap + reserved; globals = be32 s 22 } in
      tick t_args;
      incr calls;
      if !Link_io.trace then say (Printf.sprintf "[%d] %s pk=%d\n" !calls name !Link.packets);
      match (if name.[0] = '@' then Calls.effect_op c name ~accu ~sp else Calls.run c name args) with
      | Calls.Return v -> Calls.flush_code (); add_sites (); (let t0 = !lap in tick t_run; let d = ((!lap - t0) land 0x3FFFFFFF) / 1000 in let (n, t) = try Hashtbl.find per name with Not_found -> (0, 0) in Hashtbl.replace per name (n + 1, t + d)); packet 'R' 5 (Int32.of_int c.heap); packet 'K' 0 v; packet 'A' 0 0l; tick t_reply; loop ()
      | Calls.Raise v -> Calls.flush_code (); add_sites (); tick t_run; packet 'R' 5 (Int32.of_int c.heap); packet 'K' 1 v; packet 'A' 0 0l; tick t_reply; loop ()
      | Calls.Set_globals g -> Calls.flush_code (); packet 'K' 3 g; packet 'R' 5 (Int32.of_int c.heap); packet 'K' 0 unit_value; packet 'A' 0 0l; tick t_reply; loop ()
      | Calls.Exit code -> (code, s)
      | exception Calls.Need words ->
        packet 'K' 2 (Int32.of_int (max words (2 * reserved))); packet 'A' 0 0l; loop ()
      | exception Calls.Unsupported name ->
        say ("\n[host32] unsupported primitive " ^ name ^ "\n"); packet 'X' 0 0l; (255, s)
    end else if flags land 1 = 0 then (-1, s)
    else (packet 'A' 0 0l; loop ())
  in
  let code, s = try loop () with Exit -> (255, Bytes.make 54 '\000') in
  if code < 0 && u8 s 0 land 8 <> 0 then
    say ("Fatal error: exception " ^ Calls.format_exception ~globals:(be32 s 22) (be32 s 6) ^ "\n");
  say (Printf.sprintf "\n[host32] %d host calls, %s, steps %s cycles %s\n" !calls
         (if code >= 0 then "exit " ^ string_of_int code
          else if u8 s 0 land 2 <> 0 then "HALTED" else "NOT HALTED")
         (hex (be32 s 10)) (hex (be32 s 14)));
  if mcycle () <> 0 then
    Hashtbl.iter (fun name (n, t) -> say (Printf.sprintf "[host32]   %-28s %6d calls %6d kticks/call\n" name n (t / n))) per;
  if mcycle () <> 0 then
    say (Printf.sprintf "[host32] ticks (M): wait %d args %d run %d reply %d\n" (!t_wait / 1000) (!t_args / 1000) (!t_run / 1000) (!t_reply / 1000));
  code

let run ?(blob_len = 0) ?(exe = { Calls.symb = ""; crcs = ""; prims = [||]; code_words = 0 }) ~packets ~prims () =
  Calls.exe := exe;
  start ();
  (* The load packets, in slices: one stub call each. *)
  let total = String.length packets and slice = Bytes.create 1024 in
  let rec send_from pos =
    if pos < total then begin
      let n = min 1024 (total - pos) in
      Bytes.blit_string packets pos slice 0 n;
      send_buf slice n;
      send_from (pos + n)
    end
  in
  (* The packets are in the blob when there is one: sent from there, in place. *)
  if blob_len > 0 then begin
    let rec go pos = if pos < blob_len then (let n = min 4096 (blob_len - pos) in blob_send pos n; go (pos + n)) in
    go 0
  end else
  send_from 0;
  ignore (serve ~prims ());
  select 0
