(* Loading a bytecode executable onto the machine, as `zinc run` does (bin/zinc.ml,
   host/image.ml, host/protocol.ml): read its sections, renumber the C calls the core
   implements, write the code, build the global data in the machine's memory, set the
   registers and go. Everything here works in 31-bit ints and int32 words. *)

open Link_io
open Link

(* Opcodes (isa/opcode.ml): the C calls, and the effect instructions the core hands to the host. *)
let c_call1 = 93
let c_calln = 98
let perform = 149 and resume = 150 and resumeterm = 151 and reperformterm = 152

(* The sections of an executable: the trailer is the number of sections (4 bytes, big-endian)
   and a 12-byte magic; before it a table of (4-character name, big-endian length), and the
   sections just before the table, in the same order (runtime/caml/exec.h). *)
let sections (s : string) =
  let n = String.length s in
  if n < 16 || String.sub s (n - 12) 9 <> "Caml1999X" then failwith "not an OCaml bytecode executable";
  let count = Int32.to_int (String.get_int32_be s (n - 16)) in
  let table = n - 16 - (8 * count) in
  let descriptors =
    List.init count (fun i -> let p = table + (8 * i) in String.sub s p 4, Int32.to_int (String.get_int32_be s (p + 4))) in
  let total = List.fold_left (fun a (_, l) -> a + l) 0 descriptors in
  let _, secs =
    List.fold_left (fun (pos, acc) (name, len) -> pos + len, (name, String.sub s pos len) :: acc)
      (table - total, []) descriptors in
  List.rev secs

let section secs name =
  match List.assoc_opt name secs with Some s -> s | None -> failwith ("no " ^ name ^ " section")

(* The words of the data memory the machine expects around the program (host/image.ml). *)
let heap_start = 3 + 256
let ddr_data_words = 1 lsl 24
let record_words = 8
let stack_top = ddr_data_words - record_words
let fiber_slots = 64
let fiber_words = 4096
let stack_words = (256 * 1024) + (fiber_slots * fiber_words)
let fiber_record k = stack_top - stack_words + ((k + 1) * fiber_words) - record_words

let send_bytes b n = send_buf b n

(* Send [n] words of code at [base]: 'Y', the address and count, then 4 bytes a word. *)
let send_code base (b : Bytes.t) n =
  raw_packet 'Y' base (Int32.of_int n);
  send_bytes b (4 * n)

(* Walk the code (little-endian words, in [b]) as renumber_primitives does: each C call's
   primitive number becomes the core's id for it (or 0xFFFF, the host's), and the sites are
   listed with their argument counts. Effect instructions are listed as "@NAME". *)
let renumber b (prims : string array) =
  let words = Bytes.length b / 4 in
  let get i = Int32.to_int (Bytes.get_int32_le b (4 * i)) in
  let set i v = Bytes.set_int32_le b (4 * i) (Int32.of_int v) in
  let sites = ref [] in
  let pc = ref 0 in
  while !pc < words do
    let op = get !pc in
    let length =
      match Calls.shapes.[op] with
      | 'P' ->
        let name = prims.(get (!pc + 1)) in
        sites := (!pc, op - c_call1 + 1, name) :: !sites;
        set (!pc + 1) (Prim_ids.id_of_name name); 2
      | 'Q' ->
        let name = prims.(get (!pc + 2)) in
        sites := (!pc, get (!pc + 1), name) :: !sites;
        set (!pc + 2) (Prim_ids.id_of_name name); 3
      | 'S' -> let n = get (!pc + 1) in 2 + (n land 0xFFFF) + (n lsr 16)
      | 'C' -> 3 + get (!pc + 1)
      | ch ->
        if op = perform then sites := (!pc, 0, "@PERFORM") :: !sites
        else if op = resume then sites := (!pc, 0, "@RESUME") :: !sites
        else if op = resumeterm then sites := (!pc, 0, "@RESUMETERM") :: !sites
        else if op = reperformterm then sites := (!pc, 0, "@REPERFORMTERM") :: !sites;
        1 + Char.code ch - Char.code '0' in
    pc := !pc + length
  done;
  List.rev !sites

(* Load the executable whose bytes are [exe]; returns the C call sites (for [Runner.serve]).
   The machine is reset first, and started at the end. *)
let load (exe : string) =
  let secs = sections exe in
  let code_s = section secs "CODE" and data_s = section secs "DATA" in
  let prims =
    Array.of_list (List.filter (fun n -> n <> "") (String.split_on_char '\000' (section secs "PRIM"))) in
  Calls.reset ();
  Calls.exe := { Calls.symb = (try section secs "SYMB" with Failure _ -> "");
                 crcs = (try section secs "CRCS" with Failure _ -> "");
                 prims; code_words = String.length code_s / 4 };
  packet 'X' 0 0l;
  (* Code. *)
  let b = Bytes.of_string code_s in
  let words = Bytes.length b / 4 in
  if words > 1 lsl 20 then failwith "the code doesn't fit in code memory";
  let sites = renumber b prims in
  for i = 0 to words - 1 do Bytes.set_int32_be b (4 * i) (Bytes.get_int32_le b (4 * i)) done;
  let slice = 8192 in
  let rec go base =
    if base < words then begin
      let n = min slice (words - base) in
      send_code base (Bytes.sub b (4 * base) (4 * n)) n;
      go (base + n)
    end in
  go 0;
  (* Data: the atoms, the roots and the stack records, then the globals. *)
  let word_header size tag = Int32.of_int ((size lsl 10) lor tag) in
  for i = 0 to 255 do poke (3 + i) (word_header 0 i) done;
  poke 0 Calls.unit; poke 1 (Calls.val_int 0); poke 2 (Calls.val_int 0);
  let record r ~live =
    List.iter (fun n -> poke (r + n) Calls.unit) [ 0; 1; 2 ];
    poke (r + 3) 1l; poke (r + 4) (Int32.of_int r); poke (r + 5) (Int32.of_int live) in
  record stack_top ~live:1;
  for k = 0 to fiber_slots - 1 do record (fiber_record k) ~live:0 done;
  let c = { Calls.start = heap_start; heap = heap_start; limit = ddr_data_words; globals = 0l } in
  let globals = Calls.intern c data_s ~pos:0 in
  (* Registers, and go. *)
  packet 'R' 0 (Int32.of_int stack_top);
  packet 'R' 1 (Int32.of_int c.Calls.heap);
  packet 'R' 2 (Calls.atom 0);
  packet 'R' 3 globals;
  packet 'G' 0 0l;
  sites
