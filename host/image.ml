(* A memory image for the ZINC core: the bytecode for code memory, plus the
   initial contents of data memory (atoms and the global data) laid out as in
   [Zinc_fpga.Layout]. This does on the host what ocamlrun's loader does at
   startup, in particular unmarshalling the DATA section into the heap. *)

open! Base
open Zinc_isa
module Obj = Stdlib.Obj

type t =
  { code : int array (* with C_CALL operands renumbered, see [Primitive] *)
  ; primitive_at : (int * string) list (* pc of each C_CALL -> primitive name *)
  ; data : (int * int) list (* (word address, 32-bit word) *)
  ; heap : int (* first free heap word *)
  ; globals : int (* value: pointer to the global data block *)
  ; env : int (* value: initial environment, Atom(0) *)
  ; layout : Layout.t
  ; primitives : string array (* the PRIM section: C_CALL operands index it *)
  ; exe : Bytecode_exe.t
  }

(* Pack bytes into little-endian 32-bit words. *)
let words_of_bytes (b : string) =
  Array.init (String.length b / 4) ~f:(fun i -> Bytecode_exe.le32 b (4 * i))
;;

(* An OCaml string as a 32-bit block body: the bytes, padded so that the last
   byte of the block holds (block bytes - 1 - length). *)
let string_body s =
  let len = String.length s in
  let wosize = (len + 4) / 4 in
  let bytes = Bytes.make (wosize * 4) '\000' in
  Bytes.From_string.blit ~src:s ~src_pos:0 ~dst:bytes ~dst_pos:0 ~len;
  Bytes.set bytes ((wosize * 4) - 1) (Char.of_int_exn ((wosize * 4) - 1 - len));
  words_of_bytes (Bytes.to_string bytes)
;;

(* Walk the code instruction by instruction, renumbering C_CALL operands from
   the executable's PRIM table to [Primitive.id]. *)
let renumber_primitives code primitives =
  let code = Array.copy code in
  let found = ref [] in
  let remap ~pc ~at =
    let name = primitives.(code.(at)) in
    found := (pc, name) :: !found;
    code.(at)
    <- Option.value (Primitive.id_of_name name) ~default:Primitive.unsupported
  in
  let rec walk pc =
    if pc < Array.length code
    then (
      let op =
        match Opcode.of_int code.(pc) with
        | Some op -> op
        | None -> failwith (Printf.sprintf "image: bad opcode %d at %d" code.(pc) pc)
      in
      let length =
        match Opcode.shape op with
        | Primitive ->
          remap ~pc ~at:(pc + 1);
          2
        | Uint_Primitive ->
          remap ~pc ~at:(pc + 2);
          3
        | Switch ->
          let n = code.(pc + 1) in
          2 + (n land 0xFFFF) + (n lsr 16)
        | Closurerec -> 3 + code.(pc + 1)
        | _ -> 1 + Option.value_exn (Opcode.operand_words op)
      in
      walk (pc + length))
  in
  walk 0;
  code, List.rev !found
;;

let create ?(layout = Layout.bram) (exe : Bytecode_exe.t) =
  let data = ref [] in
  let heap = ref Layout.heap_start in
  let store word v = data := (word, v land Layout.mask32) :: !data in
  (* Allocate a block and return its value (pointer to field 0). *)
  let alloc ~tag ~size =
    let h = !heap in
    store h (Layout.header ~size ~tag);
    heap := h + 1 + size;
    if !heap > Layout.heap_start + Layout.semispace_words layout
    then failwith "image: global data doesn't fit in a semispace";
    h + 1
  in
  for i = 0 to 255 do
    store (Layout.atom_base + i) (Layout.header ~size:0 ~tag:i)
  done;
  store Layout.dls_word Layout.val_unit;
  store Layout.named_values_word (Layout.val_int 0);
  store Layout.host_root_word (Layout.val_int 0);
  (* Stack records: the main stack's is in use and has no parent; the fiber
     slots are free. *)
  let record r ~live =
    List.iter [ 0; 1; 2 ] ~f:(fun n -> store (r + n) Layout.val_unit);
    store (r + Layout.record_parent) 1;
    store (r + Layout.record_sp) r;
    store (r + Layout.record_live) live
  in
  record (Layout.main_record layout) ~live:1;
  for k = 0 to layout.fiber_slots - 1 do
    record (Layout.fiber_record layout k) ~live:0
  done;
  (* Values already copied, so that sharing (and any cycles) are preserved. *)
  let seen = ref [] in
  let rec copy (o : Obj.t) =
    if Obj.is_int o
    then (
      let n : int = Obj.obj o in
      if n < Layout.min_int31 || n > Layout.max_int31
      then failwith (Printf.sprintf "image: integer %d doesn't fit in 31 bits" n);
      Layout.val_int n)
    else (
      match List.Assoc.find !seen o ~equal:phys_equal with
      | Some v -> v
      | None ->
        let tag = Obj.tag o in
        if tag = Obj.string_tag
        then (
          let body = string_body (Obj.obj o : string) in
          let w = alloc ~tag ~size:(Array.length body) in
          Array.iteri body ~f:(fun i x -> store (w + i) x);
          remember o w)
        else if tag = Obj.double_array_tag
        then (
          (* Flat doubles: two words each on 32-bit, low word first. *)
          let n = Obj.size o in
          let w = alloc ~tag ~size:(2 * n) in
          for i = 0 to n - 1 do
            let bits = Int64.bits_of_float (Obj.double_field o i) in
            store (w + (2 * i)) (Int64.to_int_trunc bits);
            store (w + (2 * i) + 1) (Int64.to_int_trunc (Int64.shift_right_logical bits 32))
          done;
          remember o w)
        else if tag = Obj.double_tag
        then (
          let bits = Int64.bits_of_float (Obj.obj o : float) in
          let w = alloc ~tag ~size:2 in
          store w (Int64.to_int_trunc bits);
          store (w + 1) (Int64.to_int_trunc (Int64.shift_right_logical bits 32));
          remember o w)
        else if tag = Obj.custom_tag
        then (
          (* Recognise the boxed integers by their custom operations. *)
          let same_ops (example : Obj.t) = phys_equal (Obj.field o 0) (Obj.field example 0) in
          let words =
            if same_ops (Obj.repr 0L)
            then (
              let n : int64 = Obj.obj o in
              [ Layout.custom_int64
              ; Int64.to_int_trunc n
              ; Int64.to_int_trunc (Int64.shift_right_logical n 32)
              ])
            else if same_ops (Obj.repr 0l)
            then [ Layout.custom_int32; Int32.to_int_trunc (Obj.obj o : int32) ]
            else if same_ops (Obj.repr 0n)
            then [ Layout.custom_nativeint; Nativeint.to_int_trunc (Obj.obj o : nativeint) ]
            else failwith "image: unsupported custom block in global data"
          in
          let w = alloc ~tag ~size:(List.length words) in
          List.iteri words ~f:(fun i x -> store (w + i) x);
          remember o w)
        else if tag < Obj.no_scan_tag
        then (
          let size = Obj.size o in
          let w = alloc ~tag ~size in
          let v = remember o w in
          for i = 0 to size - 1 do
            store (w + i) (copy (Obj.field o i))
          done;
          v)
        else failwith (Printf.sprintf "image: unsupported block tag %d in global data" tag))
  and remember o w =
    let v = Layout.pointer ~word:w in
    seen := (o, v) :: !seen;
    v
  in
  let globals = copy (Bytecode_exe.data exe) in
  if Array.length (Bytecode_exe.code exe) > layout.code_words
  then
    failwith
      (Printf.sprintf
         "image: %d words of code don't fit in code memory (%d words)"
         (Array.length (Bytecode_exe.code exe))
         layout.code_words);
  let code, primitive_at =
    renumber_primitives
      (Bytecode_exe.code exe)
      (Array.of_list (Bytecode_exe.primitives exe))
  in
  { code
  ; primitive_at
  ; data = List.rev !data
  ; heap = !heap
  ; globals
  ; env = Layout.atom 0
  ; layout
  ; primitives = Array.of_list (Bytecode_exe.primitives exe)
  ; exe
  }
;;

(* The effect instructions the core hands to the host (PERFORM with no handler,
   and so on), as (pc, "@NAME"), for a program that answers the host calls itself. *)
let effect_sites t =
  let code = t.code in
  let rec walk pc acc =
    if pc >= Array.length code
    then List.rev acc
    else (
      let op = Option.value_exn (Opcode.of_int code.(pc)) in
      let length =
        match Opcode.shape op with
        | Primitive -> 2
        | Uint_Primitive -> 3
        | Switch ->
          let n = code.(pc + 1) in
          2 + (n land 0xFFFF) + (n lsr 16)
        | Closurerec -> 3 + code.(pc + 1)
        | _ -> 1 + Option.value_exn (Opcode.operand_words op)
      in
      let acc =
        match op with
        | PERFORM | RESUME | RESUMETERM | REPERFORMTERM -> (pc, "@" ^ Opcode.to_string op) :: acc
        | _ -> acc
      in
      walk (pc + length) acc)
  in
  walk 0 []
;;
