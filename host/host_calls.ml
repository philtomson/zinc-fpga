(* C primitives run on the host, for host calls (see [Zinc_fpga.Core]).

   The same code serves the simulated core (Lockstep) and the board (zinc),
   through [memory]. A primitive gets its arguments as 32-bit values and
   either returns a value, raises an OCaml exception, or asks to be run again
   with more heap reserved. It may allocate up to the reserved number of words
   at the heap pointer it is given.

   Representations, chosen to have the same shape as a 32-bit ocamlrun's:
   - a channel is a custom block [ custom_channel; fd ];
   - Int64 is a custom block [ custom_int64; low; high ], Int32 and Nativeint
     [ custom_int32 | custom_nativeint; n ];
   - a float is a 2-word double block, low word first; float arrays are flat.

   [caml_hash] and [caml_compare] are ports of runtime/hash.c and
   runtime/compare.c from OCaml 5.5.2: hash values decide Hashtbl's bucket
   order, so they must agree bit for bit. *)

open! Base
open Zinc_isa

type memory =
  { read_word : int -> int
  ; write_word : int -> int -> unit
  ; write_code : int -> int -> unit (* code word address, word *)
  }

(* Where program output goes. *)
type output =
  { write : fd:int -> string -> unit
  ; flush : fd:int -> unit
  }

(* What the program sees of its environment. The checker passes what the
   reference ocamlrund saw, so that traces match; on the board it's ours. *)
type environment =
  { executable_name : string (* Sys.executable_name before /proc/self/exe *)
  ; proc_self_exe : string option
  ; getenv : (string * string) list
  }

let board_environment = { executable_name = "zinc"; proc_self_exe = None; getenv = [] }

exception Unsupported of string

type result =
  | Return of int
  | Raise of int (* an exception value *)
  | Retry of int (* run again with this many heap words reserved *)
  | Exit of int (* caml_sys_exit: the program is finished *)
  | Set_globals of int
    (* caml_realloc_global: point the core at this global data block, then
       return () *)

exception Need of int

type call =
  { memory : memory
  ; start : int (* heap pointer when the call began *)
  ; mutable heap : int
  ; limit : int
  ; globals : int
  ; layout : Layout.t
  ; tables : Engines.Lexer_tables.t option (* lexer tables kept between calls *)
  }

let alloc c ~tag fields =
  let size = List.length fields in
  if c.heap + 1 + size > c.limit then raise (Need (c.heap + 1 + size - c.start));
  let block = c.heap in
  c.memory.write_word block (Layout.header ~size ~tag);
  List.iteri fields ~f:(fun n v -> c.memory.write_word (block + 1 + n) (v land Layout.mask32));
  c.heap <- block + 1 + size;
  Layout.pointer ~word:(block + 1)
;;

let word_of = Layout.word_of_pointer
let field c v n = c.memory.read_word (word_of v + n)
let set_field c v n x = c.memory.write_word (word_of v + n) (x land Layout.mask32)
let header c v = c.memory.read_word (word_of v - 1)
let tag c v = Layout.header_tag (header c v)
let size c v = Layout.header_size (header c v)
let is_block v = not (Layout.is_int v || Layout.is_code_pointer v)
let int v = Layout.int_of_value v
let val_int = Layout.val_int
let unit = Layout.val_unit
let bool b = val_int (Bool.to_int b)
let double_array_tag = 254

(* Strings *)
let string_value c v = Heap.string_of_block ~read_word:c.memory.read_word (word_of v)
let string c s = alloc c ~tag:Layout.string_tag (Array.to_list (Image.string_body s))

let write_string c v s =
  Array.iteri (Image.string_body s) ~f:(fun n w -> c.memory.write_word (word_of v + n) w)
;;

(* Floats as boxed values. *)
let float c x =
  let bits = Int64.bits_of_float x in
  alloc
    c
    ~tag:Layout.double_tag
    [ Int64.to_int_trunc bits; Int64.to_int_trunc (Int64.shift_right_logical bits 32) ]
;;

(* Options and exceptions *)
let some c v = alloc c ~tag:0 [ v ]
let none = val_int 0

(* A predefined exception, from its global slot (ocamlc's predef numbering:
   6 is Not_found). *)
let predefined c slot = c.memory.read_word (word_of c.globals + slot)
let not_found c = predefined c 6
let division_by_zero c = predefined c 5

(* Failure msg: a block of the exception constructor (slot 2) and the
   message. *)
let failure c msg =
  let msg = string c msg in
  alloc c ~tag:0 [ predefined c 2; msg ]
;;

(* Invalid_argument msg: a block of the exception constructor (slot 3) and
   the message. *)
let invalid_argument c msg =
  let msg = string c msg in
  alloc c ~tag:0 [ predefined c 3; msg ]
;;

(* Boxed integers: Int64 [ id; low; high ], Int32 and Nativeint [ id; n ]. *)
let int64_value c v =
  let lo = Int64.of_int (field c v 1)
  and hi = Int64.of_int (field c v 2) in
  Int64.(lo lor shift_left hi 32)
;;

let int64 c n =
  alloc
    c
    ~tag:Layout.custom_tag
    [ Layout.custom_int64
    ; Int64.to_int_trunc n
    ; Int64.to_int_trunc (Int64.shift_right_logical n 32)
    ]
;;

(* A 32-bit boxed integer's word, sign-extended. *)
let int32_value c v =
  let n = field c v 1 in
  if n land 0x8000_0000 <> 0 then n - (1 lsl 32) else n
;;

let int32 c ~id n = alloc c ~tag:Layout.custom_tag [ id; n land Layout.mask32 ]

(* An intnat (32-bit) as an OCaml int on a 32-bit machine: Val_long keeps the
   low 31 bits. *)
let val_intnat n = val_int (Layout.int_of_value ((n lsl 1) lor 1))

(* Floats: double blocks, two words, low first. *)
let double_bits c ~word =
  let lo = Int64.of_int (c.memory.read_word word)
  and hi = Int64.of_int (c.memory.read_word (word + 1)) in
  Int64.(lo lor shift_left hi 32)
;;

let float_value c v = Int64.float_of_bits (double_bits c ~word:(word_of v))


(* caml_format_float: a C format such as "%g", "%.12g" or "%f". OCaml's
   Printf implements these conversions the same way. *)
let format_float fmt x = Printf.sprintf (Stdlib.Scanf.format_from_string fmt "%f") x

(* Channels *)
(* [custom_channel; fd; buffered] *)
let channel c ~fd =
  alloc c ~tag:Layout.custom_tag [ Layout.custom_channel; val_int fd; bool true ]
;;
let channel_fd c chan = int (field c chan 1)

(* caml_format_int: OCaml's format string (like "%d", "%5x", "%-3u") applied
   to an intnat, as a 32-bit C runtime would: unsigned conversions see the
   32-bit two's complement. *)
let format_int fmt n =
  let conversion = fmt.[String.length fmt - 1] in
  let n =
    match conversion with
    | 'u' | 'x' | 'X' | 'o' -> n land Layout.mask32
    | _ -> n
  in
  let fmt =
    (* OCaml's Printf has no %u; for a non-negative value it is %d. *)
    if Char.equal conversion 'u'
    then String.prefix fmt (String.length fmt - 1) ^ "d"
    else fmt
  in
  Printf.sprintf (Stdlib.Scanf.format_from_string fmt "%d") n
;;

(* runtime/hash.c *)
module Hash = struct
  let u32 x = x land 0xFFFF_FFFF
  let rotl x n = u32 ((x lsl n) lor (x lsr (32 - n)))

  (* 32-bit multiplication. Only the low 32 bits matter, and OCaml's ints
     keep those exactly even when the full product would overflow. *)
  let mul x y = u32 (((x land 0xFFFF) * y) + (((x lsr 16) * y) lsl 16))

  let mix h d =
    let d = mul d 0xcc9e2d51 in
    let d = rotl d 15 in
    let d = mul d 0x1b873593 in
    let h = h lxor d in
    let h = rotl h 13 in
    u32 (mul h 5 + 0xe6546b64)
  ;;

  let final h =
    let h = h lxor (h lsr 16) in
    let h = mul h 0x85ebca6b in
    let h = h lxor (h lsr 13) in
    let h = mul h 0xc2b2ae35 in
    h lxor (h lsr 16)
  ;;

  let mix_double h bits =
    let hi = Int64.to_int_trunc (Int64.shift_right_logical bits 32) land 0xFFFF_FFFF
    and lo = Int64.to_int_trunc bits land 0xFFFF_FFFF in
    let hi, lo =
      if hi land 0x7FF0_0000 = 0x7FF0_0000 && lo lor (hi land 0xFFFFF) <> 0
      then 0x7FF0_0000, 1 (* all NaNs alike *)
      else if hi = 0x8000_0000 && lo = 0
      then 0, lo (* -0 is +0 *)
      else hi, lo
    in
    mix (mix h lo) hi
  ;;

  let mix_string h s =
    let len = String.length s in
    let byte i = Char.to_int s.[i] in
    let h = ref h in
    let i = ref 0 in
    while !i + 4 <= len do
      h
      := mix
           !h
           (byte !i
            lor (byte (!i + 1) lsl 8)
            lor (byte (!i + 2) lsl 16)
            lor (byte (!i + 3) lsl 24));
      i := !i + 4
    done;
    let rest = len land 3 in
    if rest > 0
    then (
      let w = ref 0 in
      if rest >= 3 then w := byte (!i + 2) lsl 16;
      if rest >= 2 then w := !w lor (byte (!i + 1) lsl 8);
      w := !w lor byte !i;
      h := mix !h !w);
    !h lxor u32 len
  ;;

  (* The header without its colour bits. *)
  let clean_header h = h land lnot 0x300

  let custom_hash c v =
    let id = field c v 0 in
    if id = Layout.custom_int64
    then (
      let x = int64_value c v in
      Some
        (u32 (Int64.to_int_trunc x) lxor u32 (Int64.to_int_trunc (Int64.shift_right_logical x 32))))
    else if id = Layout.custom_int32 || id = Layout.custom_nativeint
    then Some (u32 (field c v 1))
    else None
  ;;

  let hash c ~count ~limit ~seed obj =
    let queue_size = 256 in
    let sz = if limit < 0 || limit > queue_size then queue_size else limit in
    let queue = Array.create ~len:queue_size 0 in
    queue.(0) <- obj;
    let rd = ref 0
    and wr = ref 1
    and num = ref count
    and h = ref (u32 seed) in
    (* Copy fields into the queue, not exceeding [sz]. *)
    let enqueue_fields v ~from =
      let i = ref from in
      while !i < size c v && !wr < sz do
        queue.(!wr) <- field c v !i;
        Int.incr wr;
        Int.incr i
      done
    in
    let rec visit v =
      if not (is_block v)
      then (
        h := mix !h (u32 v);
        Int.decr num)
      else (
        let t = tag c v in
        if t = Layout.string_tag
        then (
          h := mix_string !h (string_value c v);
          Int.decr num)
        else if t = Layout.double_tag
        then (
          h := mix_double !h (double_bits c ~word:(word_of v));
          Int.decr num)
        else if t = double_array_tag
        then (
          let n = size c v / 2 in
          let i = ref 0 in
          while !i < n && !num > 0 do
            h := mix_double !h (double_bits c ~word:(word_of v + (2 * !i)));
            Int.decr num;
            Int.incr i
          done)
        else if t = 251 (* Abstract *)
        then ()
        else if t = Layout.infix_tag
        then (
          let offset = size c v * 4 in
          h := mix !h offset;
          visit (v - offset))
        else if t = 250 (* Forward *)
        then visit (field c v 0)
        else if t = 248 (* Object: Oid_val is Long_val(Field(v, 1)) *)
        then (
          h := mix !h (u32 (int (field c v 1)));
          Int.decr num)
        else if t = Layout.custom_tag
        then (
          match custom_hash c v with
          | Some n ->
            h := mix !h n;
            Int.decr num
          | None -> ())
        else if t = Layout.closure_tag
        then (
          let startenv = (field c v 1 land 0x00FF_FFFF) lsr 1 in
          h := mix !h (clean_header (header c v));
          for i = 0 to startenv - 1 do
            h := mix !h (u32 (field c v i));
            Int.decr num
          done;
          enqueue_fields v ~from:startenv)
        else (
          h := mix !h (clean_header (header c v));
          enqueue_fields v ~from:0))
    in
    while !rd < !wr && !num > 0 do
      let v = queue.(!rd) in
      Int.incr rd;
      visit v
    done;
    val_int (final !h land 0x3FFF_FFFF)
  ;;
end

(* runtime/compare.c. Returns <0, 0, >0, or [unordered] (NaN, when not
   [total]). *)
module Compare = struct
  let unordered = Int.min_value

  exception Result of int

  (* compare raises Invalid_argument with this message. *)
  exception Invalid of string

  let compare c ~total v1 v2 =
    let stack = Stack.create () in
    let rec go v1 v2 =
      if v1 = v2 && total
      then next ()
      else if not (is_block v1)
      then
        if v1 = v2
        then next ()
        else if not (is_block v2)
        then raise (Result (int v1 - int v2))
        else raise (Result (-1))
      else if not (is_block v2)
      then raise (Result 1)
      else (
        let t1 = tag c v1
        and t2 = tag c v2 in
        let norm t = if t = Layout.infix_tag then Layout.closure_tag else t in
        if norm t1 <> norm t2
        then raise (Result (norm t1 - norm t2))
        else if t1 = Layout.string_tag
        then (
          let s1 = string_value c v1
          and s2 = string_value c v2 in
          let n = Int.min (String.length s1) (String.length s2) in
          let r = String.compare (String.prefix s1 n) (String.prefix s2 n) in
          if r <> 0
          then raise (Result (if r < 0 then -1 else 1))
          else if String.length s1 <> String.length s2
          then raise (Result (String.length s1 - String.length s2))
          else next ())
        else if t1 = Layout.double_tag
        then (
          compare_floats (float_value c v1) (float_value c v2);
          next ())
        else if t1 = double_array_tag
        then (
          let n1 = size c v1 / 2
          and n2 = size c v2 / 2 in
          if n1 <> n2 then raise (Result (n1 - n2));
          for i = 0 to n1 - 1 do
            let f v = Int64.float_of_bits (double_bits c ~word:(word_of v + (2 * i))) in
            compare_floats (f v1) (f v2)
          done;
          next ())
        else if t1 = Layout.closure_tag || t1 = Layout.infix_tag
        then raise (Invalid "compare: functional value")
        else if t1 = Layout.no_scan_tag
        then raise (Invalid "compare: abstract value")
        else if t1 = 245
        then raise (Invalid "compare: continuation value")
        else if t1 = Layout.custom_tag
        then (
          let id1 = field c v1 0
          and id2 = field c v2 0 in
          if id1 <> id2 then raise (Result (if id1 < id2 then -1 else 1));
          let r =
            if id1 = Layout.custom_int64
            then Int64.compare (int64_value c v1) (int64_value c v2)
            else if id1 = Layout.custom_int32 || id1 = Layout.custom_nativeint
            then Int.compare (int32_value c v1) (int32_value c v2)
            else raise (Unsupported "caml_compare: custom block")
          in
          if r <> 0 then raise (Result r) else next ())
        else (
          let s1 = size c v1
          and s2 = size c v2 in
          if s1 <> s2
          then raise (Result (s1 - s2))
          else if s1 = 0
          then next ()
          else (
            (* Remember fields 1 .. s1-1, carry on with field 0. *)
            if s1 > 1 then Stack.push stack (v1, v2, 1, s1);
            go (field c v1 0) (field c v2 0))))
    and compare_floats d1 d2 =
      if Float.( < ) d1 d2
      then raise (Result (-1))
      else if Float.( > ) d1 d2
      then raise (Result 1)
      else if Float.( <> ) d1 d2
      then
        if not total
        then raise (Result unordered)
        else if Float.( = ) d1 d1
        then raise (Result 1)
        else if Float.( = ) d2 d2
        then raise (Result (-1))
    and next () =
      match Stack.pop stack with
      | None -> raise (Result 0)
      | Some (a, b, i, n) ->
        if i + 1 < n then Stack.push stack (a, b, i + 1, n);
        go (field c a i) (field c b i)
    in
    try go v1 v2 with
    | Result r -> r
  ;;
end

(* Float functions with C's semantics (OCaml's Float uses the same libm). *)
let float_unary = function
  | "caml_sqrt_float" -> Some Stdlib.Float.sqrt
  | "caml_exp_float" -> Some Stdlib.Float.exp
  | "caml_log_float" -> Some Stdlib.Float.log
  | "caml_log10_float" -> Some Stdlib.Float.log10
  | "caml_log2_float" -> Some Stdlib.Float.log2
  | "caml_exp2_float" -> Some Stdlib.Float.exp2
  | "caml_expm1_float" -> Some Stdlib.Float.expm1
  | "caml_log1p_float" -> Some Stdlib.Float.log1p
  | "caml_sin_float" -> Some Stdlib.Float.sin
  | "caml_cos_float" -> Some Stdlib.Float.cos
  | "caml_tan_float" -> Some Stdlib.Float.tan
  | "caml_asin_float" -> Some Stdlib.Float.asin
  | "caml_acos_float" -> Some Stdlib.Float.acos
  | "caml_atan_float" -> Some Stdlib.Float.atan
  | "caml_sinh_float" -> Some Stdlib.Float.sinh
  | "caml_cosh_float" -> Some Stdlib.Float.cosh
  | "caml_tanh_float" -> Some Stdlib.Float.tanh
  | "caml_ceil_float" -> Some Stdlib.Float.ceil
  | "caml_floor_float" -> Some Stdlib.Float.floor
  | "caml_trunc_float" -> Some Stdlib.Float.trunc
  | "caml_round_float" -> Some Stdlib.Float.round
  | "caml_cbrt_float" -> Some Stdlib.Float.cbrt
  | "caml_abs_float" -> Some Stdlib.Float.abs
  | _ -> None
;;

let float_binary = function
  | "caml_atan2_float" -> Some Stdlib.Float.atan2
  | "caml_power_float" -> Some Stdlib.Float.pow
  | "caml_fmod_float" -> Some Stdlib.Float.rem
  | "caml_hypot_float" -> Some Stdlib.Float.hypot
  | "caml_copysign_float" -> Some Stdlib.Float.copy_sign
  | "caml_nextafter_float" -> Some Stdlib.Float.next_after
  | _ -> None
;;

(* Boxed integers: [caml_int64_add], [caml_int32_div], ... Values are
   Int64.t, wrapped to 32 bits for Int32 and Nativeint. *)
type boxed_kind =
  | I32
  | I64
  | Native

let boxed_op name =
  let kinds = [ "caml_int32_", I32; "caml_int64_", I64; "caml_nativeint_", Native ] in
  List.find_map kinds ~f:(fun (prefix, kind) ->
    Option.map (String.chop_prefix name ~prefix) ~f:(fun op -> kind, op))
;;

let boxed c ~kind op args =
  let arg n = List.nth_exn args n in
  let wrap x =
    match kind with
    | I64 -> x
    | I32 | Native -> Int64.of_int32 (Int64.to_int32_trunc x)
  in
  let value v =
    match kind with
    | I64 -> int64_value c v
    | I32 | Native -> Int64.of_int (int32_value c v)
  in
  let box x =
    match kind with
    | I64 -> int64 c x
    | I32 -> int32 c ~id:Layout.custom_int32 (Int64.to_int_trunc x)
    | Native -> int32 c ~id:Layout.custom_nativeint (Int64.to_int_trunc x)
  in
  let bits = if (match kind with I64 -> true | _ -> false) then 64 else 32 in
  let a () = value (arg 0) in
  let b () = value (arg 1) in
  let shift f = Return (box (wrap (f (a ()) (int (arg 1) land (bits - 1))))) in
  let divide f =
    if Int64.equal (b ()) 0L
    then Raise (division_by_zero c)
    else Return (box (wrap (f (a ()) (b ()))))
  in
  match op with
  | "add" -> Return (box (wrap Int64.(a () + b ())))
  | "sub" -> Return (box (wrap Int64.(a () - b ())))
  | "mul" -> Return (box (wrap Int64.(a () * b ())))
  | "div" -> divide Int64.( / )
  | "mod" -> divide Int64.rem
  | "and" -> Return (box Int64.(a () land b ()))
  | "or" -> Return (box Int64.(a () lor b ()))
  | "xor" -> Return (box Int64.(a () lxor b ()))
  | "neg" -> Return (box (wrap (Int64.neg (a ()))))
  | "shift_left" -> shift Int64.shift_left
  | "shift_right" -> shift Int64.shift_right
  | "shift_right_unsigned" ->
    let mask = if bits = 64 then (-1L) else 0xFFFF_FFFFL in
    shift (fun x n -> Int64.shift_right_logical (Int64.( land ) x mask) n)
  | "of_int" -> Return (box (wrap (Int64.of_int (int (arg 0)))))
  | "to_int" -> Return (val_intnat (Int64.to_int_trunc (a ())))
  | "of_float" -> Return (box (wrap (Int64.of_float (float_value c (arg 0)))))
  | "to_float" -> Return (float c (Int64.to_float (a ())))
  | "compare" -> Return (val_int (Int64.compare (a ()) (b ())))
  | "of_int32" | "of_nativeint" -> Return (box (wrap (Int64.of_int (int32_value c (arg 0)))))
  | "to_int32" | "to_nativeint" ->
    Return (int32 c ~id:(if String.equal op "to_int32" then Layout.custom_int32 else Layout.custom_nativeint) (Int64.to_int_trunc (a ())))
  | "bits_of_float" ->
    (match kind with
     | I64 -> Return (box (Int64.bits_of_float (float_value c (arg 0))))
     | I32 | Native ->
       Return (box (Int64.of_int32 (Int32.bits_of_float (float_value c (arg 0))))))
  | "float_of_bits" ->
    (match kind with
     | I64 -> Return (float c (Int64.float_of_bits (a ())))
     | I32 | Native -> Return (float c (Int32.float_of_bits (Int64.to_int32_trunc (a ())))))
  | "format" ->
    let fmt = string_value c (arg 0) in
    let x = value (arg 1) in
    let conversion = fmt.[String.length fmt - 1] in
    let x =
      match conversion, kind with
      | ('u' | 'x' | 'X' | 'o'), (I32 | Native) -> Int64.(x land 0xFFFF_FFFFL)
      | _ -> x
    in
    (* The format may already carry a size modifier (l, L or n): replace it
       with OCaml's L for an int64 argument. *)
    let flags =
      String.rstrip (String.prefix fmt (String.length fmt - 1)) ~drop:(fun ch ->
        Char.equal ch 'l' || Char.equal ch 'L' || Char.equal ch 'n')
    in
    let fmt = flags ^ "L" ^ String.of_char conversion in
    Return (string c (Printf.sprintf (Stdlib.Scanf.format_from_string fmt "%Ld") x))
  | "of_string" ->
    (match
       match kind with
       | I64 -> Stdlib.Int64.of_string_opt (string_value c (arg 0))
       | I32 -> Option.map (Stdlib.Int32.of_string_opt (string_value c (arg 0))) ~f:Int64.of_int32
       | Native ->
         Option.map (Stdlib.Int32.of_string_opt (string_value c (arg 0))) ~f:Int64.of_int32
     with
     | Some x -> Return (box x)
     | None ->
       let prefix = match kind with I64 -> "Int64" | I32 -> "Int32" | Native -> "Nativeint" in
       Raise (failure c (prefix ^ ".of_string")))
  | _ -> raise (Unsupported ("caml_" ^ op))
;;

(* Bigarrays (1-D): [custom_bigarray; kind; layout; length; data words...].
   Kinds as in Bigarray: 0 float32, 1 float64, 2 sint8, 3 uint8, 4 sint16,
   5 uint16, 6 int32, 7 int64, 8 caml_int, 9 nativeint, 12 char. *)
module Bigarray = struct
  let element_bytes = function
    | 0 | 6 | 8 | 9 -> 4
    | 1 | 7 -> 8
    | 2 | 3 | 12 -> 1
    | 4 | 5 -> 2
    | kind -> raise (Unsupported (Printf.sprintf "bigarray kind %d" kind))
  ;;

  let kind c ba = int (field c ba 1)
  let layout c ba = int (field c ba 2)
  let length c ba = int (field c ba 3)
  let data_word = 4

  (* A view's underlying bigarray and the byte offset into it. *)
  let rec resolve c ba ~ofs =
    if field c ba 0 = Layout.custom_bigarray_view
    then resolve c (field c ba 4) ~ofs:(ofs + int (field c ba 5))
    else ba, ofs
  ;;

  (* Read [n] bytes at byte offset [ofs] of the data, little-endian. *)
  let read c ba ~ofs ~n =
    let ba, ofs = resolve c ba ~ofs in
    List.fold (List.init n ~f:Fn.id) ~init:0L ~f:(fun acc k ->
      let byte_ofs = ofs + k in
      let w = field c ba (data_word + (byte_ofs / 4)) in
      let byte = (w lsr (8 * (byte_ofs % 4))) land 0xFF in
      let shift = 8 * k in
      Int64.(acc lor shift_left (of_int byte) shift))
  ;;

  let write c ba ~ofs ~n x =
    let ba, ofs = resolve c ba ~ofs in
    for k = 0 to n - 1 do
      let byte_ofs = ofs + k in
      let i = data_word + (byte_ofs / 4) in
      let shift = 8 * (byte_ofs % 4) in
      let byte_shift = 8 * k in
      let byte = Int64.(to_int_trunc (shift_right_logical x byte_shift)) land 0xFF in
      let w = field c ba i in
      set_field c ba i (w land lnot (0xFF lsl shift) lor (byte lsl shift))
    done
  ;;

  let create c ~kind ~layout ~length =
    let bytes = length * element_bytes kind in
    let words = (bytes + 3) / 4 in
    alloc
      c
      ~tag:Layout.custom_tag
      ([ Layout.custom_bigarray; val_int kind; val_int layout; val_int length ]
       @ List.init words ~f:(fun _ -> 0))
  ;;

  (* The element at (0-based) [i] as an OCaml value, and back. *)
  let get c ba i =
    let k = kind c ba in
    let n = element_bytes k in
    let x = read c ba ~ofs:(i * n) ~n in
    let sign bits =
      let unused = 64 - bits in
      Int64.(shift_right (shift_left x unused) unused)
    in
    match k with
    | 0 -> float c (Int32.float_of_bits (Int64.to_int32_trunc x))
    | 1 -> float c (Int64.float_of_bits x)
    | 2 -> val_int (Int64.to_int_trunc (sign 8))
    | 4 -> val_int (Int64.to_int_trunc (sign 16))
    | 3 | 5 | 12 -> val_int (Int64.to_int_trunc x)
    | 6 -> int32 c ~id:Layout.custom_int32 (Int64.to_int_trunc x)
    | 7 -> int64 c x
    | 8 -> val_intnat (Int64.to_int_trunc x)
    | 9 -> int32 c ~id:Layout.custom_nativeint (Int64.to_int_trunc x)
    | _ -> raise (Unsupported "bigarray kind")
  ;;

  let set c ba i v =
    let k = kind c ba in
    let n = element_bytes k in
    let x =
      match k with
      | 0 -> Int64.of_int32 (Int32.bits_of_float (float_value c v))
      | 1 -> Int64.bits_of_float (float_value c v)
      | 2 | 3 | 4 | 5 | 12 | 8 -> Int64.of_int (int v)
      | 6 | 9 -> Int64.of_int (int32_value c v)
      | 7 -> int64_value c v
      | _ -> raise (Unsupported "bigarray kind")
    in
    write c ba ~ofs:(i * n) ~n x
  ;;

  (* Fortran layout (1) indexes from 1. *)
  let index c ba i = if layout c ba = 1 then i - 1 else i
end

(* caml_lxm_next, from runtime/prng.c: the state is an Int64 bigarray
   [a; s; x0; x1]. *)
let lxm_next c ba =
  let get i = Bigarray.read c ba ~ofs:(8 * i) ~n:8 in
  let set i x = Bigarray.write c ba ~ofs:(8 * i) ~n:8 x in
  let open Int64 in
  let a = get 0
  and s = get 1
  and x0 = get 2
  and x1 = get 3 in
  let mix z = (z lxor shift_right_logical z 32) * 0xdaba0b6eb09322e3L in
  let z = s + x0 in
  let z = mix (mix z) in
  let z = z lxor shift_right_logical z 32 in
  set 1 ((s * 0xd1342543de82ef95L) + a);
  let rotl x k = shift_left x k lor shift_right_logical x (Int.( - ) 64 k) in
  let q1 = x1 lxor x0 in
  let q0 = rotl x0 24 in
  let q0 = q0 lxor q1 lxor shift_left q1 16 in
  let q1 = rotl q1 37 in
  set 2 q0;
  set 3 q1;
  int64 c z
;;

(* The bytes of a string as a little-endian integer, for the
   caml_{string,bytes}_{get,set}{16,32,64} primitives. *)
(* A string's or bytes' length, and one byte of it, reading only the words
   that hold them: a buffer can be large, and each read is a trip to the
   board. *)
let byte_at c v i = (c.memory.read_word (word_of v + (i / 4)) lsr (8 * (i % 4))) land 0xFF

let bytes_length c v =
  let size = Layout.header_size (c.memory.read_word (word_of v - 1)) in
  (size * 4) - 1 - byte_at c v ((size * 4) - 1)
;;

(* Byte [i] of a string or bytes block. *)
let set_byte c v i b =
  let w = word_of v + (i / 4) in
  let shift = 8 * (i % 4) in
  let old = c.memory.read_word w in
  c.memory.write_word w (old land lnot (0xFF lsl shift) lor ((b land 0xFF) lsl shift))
;;

let bytes_get c v ~pos ~n =
  if pos < 0 || pos + n > bytes_length c v
  then None
  else
    Some
      (List.fold (List.init n ~f:Fn.id) ~init:0L ~f:(fun acc k ->
         Int64.(acc lor shift_left (of_int (byte_at c v Stdlib.(pos + k))) Stdlib.(8 * k))))
;;

let bytes_set c v ~pos ~n x =
  if pos < 0 || pos + n > bytes_length c v
  then false
  else (
    for k = 0 to n - 1 do
      set_byte c v (pos + k) (Int64.to_int_trunc (Int64.shift_right_logical x (8 * k)) land 0xFF)
    done;
    true)
;;

(* Named values (caml_register_named_value): a list of (name, value) pairs in
   word named_values_word, where the collector finds them. *)
let named_value c name =
  let rec find l =
    if Layout.is_int l
    then None
    else (
      let pair = field c l 0 in
      if String.equal (string_value c (field c pair 0)) name
      then Some (field c pair 1)
      else find (field c l 1))
  in
  find (c.memory.read_word Layout.named_values_word)
;;

let named_exception c name =
  match named_value c name with
  | Some v -> v
  | None -> failwith (Printf.sprintf "named value %s isn't registered" name)
;;

(* Effect.Unhandled eff (caml_make_unhandled_effect_exn). Callback.register_exception
   registers the constructor (the tag 248 block). *)
let unhandled_effect c eff = alloc c ~tag:0 [ named_exception c "Effect.Unhandled"; eff ]
;;

(* Fibers (see Layout): the record of a stack handle, and taking a
   continuation's stack (caml_continuation_use_noexc). *)
let record_of_handle v = Layout.word_of_pointer v
let null_stack = 1

let continuation_use c cont =
  let v = field c cont 0 in
  set_field c cont 0 null_stack;
  v
;;


(* The host's file system and clock, for programs that use them (the
   toplevel reads .cmi files and stdin). *)
type system =
  { open_file : string -> flags:string list -> (int, string) Result.t
    (* flags: "rdonly", "wronly", "append", "creat", "trunc", "excl", ... *)
  ; read : fd:int -> len:int -> string (* "" at end of file *)
  ; seek : fd:int -> int -> unit
  ; size : fd:int -> int
  ; close : fd:int -> unit
  ; file_exists : string -> bool
  ; is_directory : string -> bool
  ; read_directory : string -> string list
  ; getcwd : unit -> string
  ; time : unit -> float
  ; isatty : fd:int -> bool
  }

let no_system =
  { open_file = (fun path ~flags:_ -> Error (path ^ ": No such file or directory"))
  ; read = (fun ~fd:_ ~len:_ -> "")
  ; seek = (fun ~fd:_ _ -> ())
  ; size = (fun ~fd:_ -> 0)
  ; close = (fun ~fd:_ -> ())
  ; file_exists = (fun _ -> false)
  ; is_directory = (fun _ -> false)
  ; read_directory = (fun _ -> [])
  ; getcwd = (fun () -> "/")
  ; time = (fun () -> 0.)
  ; isatty = (fun ~fd:_ -> false)
  }
;;

(* Ethernet frames, for a network stack in the program (the externals in
   test/net/zinc_net.ml). The tools that have a link set [net]. *)
type net =
  { send : string -> unit
  ; receive : timeout_ms:int -> string (* "" if none arrives in time *)
  ; time_ms : unit -> int (* from any fixed start *)
  ; entropy : int -> string (* that many random bytes, fit for seeding *)
  }

let net : net option ref = ref None

(* What lasts from one host call to the next: input channel buffers (by
   fd), and the code the toplevel compiles at run time (where the next
   piece goes, and the primitives its C_CALLs name). *)
module State = struct
  type input =
    { mutable buf : string
    ; mutable pos : int
    ; mutable offset : int (* file position just after [buf] *)
    }

  let inputs : (int, input) Hashtbl.t = Hashtbl.create (module Int)
  let code_top : int option ref = ref None
  let primitives_at : (int, string) Hashtbl.t = Hashtbl.create (module Int)
  let code : (int, int) Hashtbl.t = Hashtbl.create (module Int) (* pc -> word *)
  let next_oid = ref (1 lsl 28)
  let tables = Engines.Lexer_tables.create ()

  let reset () =
    Engines.Lexer_tables.clear tables;
    Hashtbl.clear inputs;
    code_top := None;
    Hashtbl.clear primitives_at;
    Hashtbl.clear code;
    next_oid := 1 lsl 28
  ;;
end

let sys_error c msg =
  let msg = string c msg in
  alloc c ~tag:0 [ predefined c 1; msg ]
;;

let end_of_file c = predefined c 4

let input_state fd =
  Hashtbl.find_or_add State.inputs fd ~default:(fun () ->
    { State.buf = ""; pos = 0; offset = 0 })
;;

let available (st : State.input) = String.length st.buf - st.pos

(* Read more into the buffer: how many bytes arrived (0 at end of file). *)
let fill system fd (st : State.input) =
  let more = system.read ~fd ~len:65536 in
  st.buf <- String.drop_prefix st.buf st.pos ^ more;
  st.pos <- 0;
  st.offset <- st.offset + String.length more;
  String.length more
;;

(* Make sure [n] bytes are buffered, if the file has them. *)
let rec ensure system fd st n = if available st < n && fill system fd st > 0 then ensure system fd st n

(* The heap allocator for Intern: blocks with () fields, within the call's
   reservation (asking for a bigger one if need be). *)
let intern_heap c =
  { Intern.alloc_block =
      (fun ~tag ~size ->
        if c.heap + 1 + size > c.limit then raise (Need (c.heap + 1 + size - c.start));
        let block = c.heap in
        c.memory.write_word block (Layout.header ~size ~tag);
        for n = 1 to size do
          c.memory.write_word (block + n) unit
        done;
        c.heap <- block + 1 + size;
        Layout.pointer ~word:(block + 1))
  ; set_field = (fun v n x -> set_field c v n x)
  ; set_word = (fun w x -> c.memory.write_word w (x land Layout.mask32))
  ; fresh_oid =
      (fun () ->
        let id = !State.next_oid in
        Int.incr State.next_oid;
        val_int id)
  }
;;

(* Unmarshal the object at [pos] of [s]. *)
let intern c s ~pos =
  let h = Intern.read_header s ~pos in
  (* Ask for the whole reservation up front rather than failing part-way. *)
  if c.heap + h.words + 16 > c.limit then raise (Need (c.heap + h.words + 16 - c.start));
  fst (Intern.input (intern_heap c) s ~pos)
;;

(* Weak arrays and ephemerons hold their keys and data strongly here (the
   collector never clears them, which is allowed). Layout as the runtime's:
   [link; data; key 0; key 1; ...]; an empty slot holds [ephe_none]. *)
let ephe_none = Layout.atom 251
let ephe_first_key = 2

let ephe_get c e i =
  let v = field c e i in
  if v = ephe_none then none else some c v
;;

let public_method c obj tag =
  let meths = field c obj 0 in
  let li = ref 3
  and hi = ref (field c meths 0) in
  let signed v = Layout.int_of_value v * 2 + 1 in
  ignore signed;
  let as_int v = if v land 0x8000_0000 <> 0 then v - (1 lsl 32) else v in
  while !li < !hi do
    let mi = ((!li + !hi) lsr 1) lor 1 in
    if as_int tag < as_int (field c meths mi) then hi := mi - 2 else li := mi
  done;
  field c meths (!li - 1)
;;

(* Primitives for the toplevel and the compiler libraries, which the
   programs in the test suite don't use. *)
let run_more ~(output : output) ~environment ~system ~(image : Image.t) c name args =
  ignore output;
  let arg n = List.nth_exn args n in
  let iarg n = int (arg n) in
  let return v = Some (Return v) in
  let chan_fd n = channel_fd c (arg n) in
  match name with
  (* Files *)
  | "caml_sys_open" ->
    let path = string_value c (arg 0) in
    let names =
      [| "rdonly"; "wronly"; "append"; "creat"; "trunc"; "excl"; "binary"; "text"; "nonblock" |]
    in
    let rec flags l = if Layout.is_int l then [] else names.(int (field c l 0)) :: flags (field c l 1) in
    (match system.open_file path ~flags:(flags (arg 1)) with
     | Ok fd -> return (val_int fd)
     | Error msg -> Some (Raise (sys_error c msg)))
  | "caml_sys_close" ->
    system.close ~fd:(iarg 0);
    Hashtbl.remove State.inputs (iarg 0);
    return unit
  | "caml_sys_file_exists" -> return (bool (system.file_exists (string_value c (arg 0))))
  | "caml_sys_is_directory" ->
    let path = string_value c (arg 0) in
    if system.file_exists path
    then return (bool (system.is_directory path))
    else Some (Raise (sys_error c (path ^ ": No such file or directory")))
  | "caml_sys_is_regular_file" ->
    let path = string_value c (arg 0) in
    return (bool (system.file_exists path && not (system.is_directory path)))
  | "caml_sys_read_directory" ->
    let entries = system.read_directory (string_value c (arg 0)) in
    let strings = List.map entries ~f:(string c) in
    return (if List.is_empty strings then Layout.atom 0 else alloc c ~tag:0 strings)
  | "caml_sys_getcwd" -> return (string c (system.getcwd ()))
  (* The network. A receive waits here, with the core stopped. *)
  | ("zinc_net_send" | "zinc_net_receive" | "zinc_net_time_ms" | "zinc_net_entropy")
    when Option.is_none !net ->
    Some (Raise (failure c "no network: set ZINC_NET"))
  | "zinc_net_send" ->
    let length = Int.min (iarg 1) (bytes_length c (arg 0)) in
    let frame = String.init length ~f:(fun k -> Char.of_int_exn (byte_at c (arg 0) k)) in
    (Option.value_exn !net).send frame;
    return unit
  | "zinc_net_receive" ->
    let frame = (Option.value_exn !net).receive ~timeout_ms:(iarg 1) in
    (* The last four bytes get the time, so that asking for it costs the
       program no call of its own. *)
    let room = bytes_length c (arg 0) - 4 in
    let n = Int.min (String.length frame) room in
    for k = 0 to n - 1 do
      set_byte c (arg 0) k (Char.to_int frame.[k])
    done;
    let time = (Option.value_exn !net).time_ms () land 0x3FFF_FFFF in
    for k = 0 to 3 do
      set_byte c (arg 0) (room + k) ((time lsr (8 * k)) land 0xFF)
    done;
    return (val_int n)
  | "zinc_net_entropy" ->
    let bytes = (Option.value_exn !net).entropy (bytes_length c (arg 0)) in
    String.iteri bytes ~f:(fun k byte -> set_byte c (arg 0) k (Char.to_int byte));
    return unit
  | "zinc_net_time_ms" ->
    return (val_int ((Option.value_exn !net).time_ms () land 0x3FFF_FFFF))
  (* mirage-crypto, at start-up: no special instructions here, and no
     hardware random numbers. *)
  | "mc_detect_cpu_features" | "mc_entropy_detect" -> return unit
  | "mc_cpu_rng_type" -> return (val_int 0)
  (* Sizes and code paths it asks for before any cipher is used. *)
  | "mc_poly1305_mac_size" -> return (val_int 16)
  | "mc_ghash_key_size" | "mc_des_key_size" | "mc_poly1305_ctx_size" -> return (val_int 0)
  | "mc_aes_mode" | "mc_ghash_mode" | "mc_misc_mode" -> return (val_int 0)
  | "caml_sys_time" | "caml_sys_time_include_children" -> return (float c (system.time ()))
  | "caml_sys_isatty" -> return (bool (system.isatty ~fd:(chan_fd 0)))
  | "caml_sys_getenv_opt" | "caml_sys_unsafe_getenv" ->
    (match List.Assoc.find environment.getenv (string_value c (arg 0)) ~equal:String.equal with
     | Some v -> if String.equal name "caml_sys_getenv_opt" then return (some c (string c v)) else return (string c v)
     | None -> if String.equal name "caml_sys_getenv_opt" then return none else Some (Raise (not_found c)))
  | "caml_sys_get_argv" ->
    let exe = string c environment.executable_name in
    let argv = alloc c ~tag:0 [ exe ] in
    return (alloc c ~tag:0 [ exe; argv ])
  | "caml_sys_modify_argv" -> return unit
  (* Where the standard library is: OCAMLLIB, if set, overrides this. *)
  | "caml_sys_const_standard_library_default" -> return (string c "/usr/local/lib/ocaml")
  | "caml_sys_get_stdlib_dirs" -> return (alloc c ~tag:0 [ arg 0; none ])
  (* Input channels *)
  | "caml_ml_open_descriptor_in_with_flags" | "caml_ml_open_descriptor_out_with_flags" ->
    return (channel c ~fd:(iarg 0))
  | "caml_channel_descriptor" -> return (val_int (chan_fd 0))
  | "caml_ml_set_binary_mode" | "caml_ml_set_channel_name" -> return unit
  | "caml_ml_is_binary_mode" -> return (bool true)
  | "caml_ml_close_channel" ->
    let fd = chan_fd 0 in
    if fd > 2 then system.close ~fd;
    Hashtbl.remove State.inputs fd;
    return unit
  | "caml_ml_input" ->
    let fd = chan_fd 0 in
    let st = input_state fd in
    if available st = 0 then ignore (fill system fd st : int);
    let n = Int.min (iarg 3) (available st) in
    for k = 0 to n - 1 do
      set_byte c (arg 1) (iarg 2 + k) (Char.to_int st.buf.[st.pos + k])
    done;
    st.pos <- st.pos + n;
    return (val_int n)
  | "caml_ml_input_char" ->
    let fd = chan_fd 0 in
    let st = input_state fd in
    ensure system fd st 1;
    if available st = 0
    then Some (Raise (end_of_file c))
    else (
      let ch = st.buf.[st.pos] in
      st.pos <- st.pos + 1;
      return (val_int (Char.to_int ch)))
  | "caml_ml_input_int" ->
    let fd = chan_fd 0 in
    let st = input_state fd in
    ensure system fd st 4;
    if available st < 4
    then Some (Raise (end_of_file c))
    else (
      let v = Intern.be st.buf st.pos 4 in
      st.pos <- st.pos + 4;
      return (val_int (if v land 0x8000_0000 <> 0 then v - (1 lsl 32) else v)))
  | "caml_ml_input_scan_line" ->
    let fd = chan_fd 0 in
    let st = input_state fd in
    let rec scan from =
      match String.index_from st.buf from '\n' with
      | Some i -> i - st.pos + 1
      | None ->
        let seen = available st in
        if fill system fd st = 0 then -available st else scan (st.pos + seen)
    in
    return (val_int (if available st = 0 && fill system fd st = 0 then 0 else scan st.pos))
  | "caml_ml_seek_in" | "caml_ml_seek_in_64" ->
    let fd = chan_fd 0 in
    let st = input_state fd in
    let pos = if String.equal name "caml_ml_seek_in" then iarg 1 else Int64.to_int_exn (int64_value c (arg 1)) in
    system.seek ~fd pos;
    st.buf <- "";
    st.pos <- 0;
    st.offset <- pos;
    return unit
  | "caml_ml_pos_in" ->
    let st = input_state (chan_fd 0) in
    return (val_int (st.offset - available st))
  | "caml_ml_channel_size" -> return (val_int (system.size ~fd:(chan_fd 0)))
  | "caml_input_value" ->
    let fd = chan_fd 0 in
    let st = input_state fd in
    ensure system fd st 32;
    let h = Intern.read_header st.buf ~pos:st.pos in
    ensure system fd st (h.header_len + h.data_len);
    let v = intern c st.buf ~pos:st.pos in
    st.pos <- st.pos + h.header_len + h.data_len;
    return v
  | "caml_input_value_from_bytes" ->
    let s = string_value c (arg 0) in
    return (intern c s ~pos:(iarg 1))
  | "caml_marshal_data_size" ->
    let s = string_value c (arg 0) in
    return (val_int (Intern.read_header s ~pos:(iarg 1)).data_len)
  (* The toplevel's view of itself *)
  | "caml_dynlink_get_bytecode_sections"
    when not (Layout.is_int (c.memory.read_word Layout.host_root_word)) ->
    (* Built once (it never changes), and kept where the collector looks. *)
    return (c.memory.read_word Layout.host_root_word)
  | "caml_dynlink_get_bytecode_sections" ->
    let section n =
      match List.Assoc.find image.exe.sections n ~equal:String.equal with
      | Some s -> intern c s ~pos:0
      | None -> unit
    in
    let symb = section "SYMB" in
    let crcs = section "CRCS" in
    let rec list = function
      | [] -> val_int 0
      | x :: rest ->
        let tail = list rest in
        alloc c ~tag:0 [ string c x; tail ]
    in
    let prims = list (Array.to_list image.primitives) in
    let sections = alloc c ~tag:0 [ symb; crcs; prims; val_int 0 ] in
    c.memory.write_word Layout.host_root_word sections;
    return sections
  | "caml_get_global_data" -> return c.globals
  | "caml_realloc_global" ->
    let old = c.globals in
    let actual = size c old in
    let requested = iarg 0 in
    if requested < actual
    then return unit
    else (
      let n = (requested + 0x100) land lnot 0xFF in
      let v = (intern_heap c).alloc_block ~tag:0 ~size:n in
      for k = 0 to actual - 1 do
        set_field c v k (field c old k)
      done;
      for k = actual to n - 1 do
        set_field c v k (val_int 0)
      done;
      Some (Set_globals v))
  | "caml_reify_bytecode" ->
    (* The code, a char bigarray: [custom_bigarray; kind; layout; length;
       bytes...], packed little-endian like opcodes. *)
    let prog = arg 0 in
    let bytes = int (field c prog 3) in
    let words =
      Array.init (bytes / 4) ~f:(fun k ->
        Int64.to_int_trunc (Bigarray.read c prog ~ofs:(4 * k) ~n:4))
    in
    let words = Array.append words [| Opcode.to_int RETURN; 1 |] in
    if not (String.is_empty (Option.value (Stdlib.Sys.getenv_opt "ZINC_DEBUG_REIFY") ~default:""))
    then
      Stdio.eprintf
        "[reify] %d bytes: %s\n%!"
        bytes
        (String.concat
           ~sep:" "
           (Array.to_list
              (Array.map words ~f:(fun w ->
                 match Opcode.of_int w with
                 | Some op when w < 200 -> Printf.sprintf "%d(%s)" w (Opcode.to_string op)
                 | _ -> Int.to_string w))));
    let code, found = Image.renumber_primitives words image.primitives in
    let base = Option.value !State.code_top ~default:(Array.length image.code) in
    if base + Array.length code > image.layout.code_words
    then failwith "caml_reify_bytecode: out of code memory";
    Array.iteri code ~f:(fun k w ->
      c.memory.write_code (base + k) w;
      Hashtbl.set State.code ~key:(base + k) ~data:words.(k));
    List.iter found ~f:(fun (pc, name) ->
      Hashtbl.set State.primitives_at ~key:(base + pc) ~data:name);
    State.code_top := Some (base + Array.length code);
    let closure =
      alloc c ~tag:Layout.closure_tag [ Layout.code_pointer base; Layout.closinfo ~arity:0 ~delta:2 ]
    in
    let bytecode = alloc c ~tag:251 [ val_int base; val_int (Array.length code) ] in
    return (alloc c ~tag:0 [ bytecode; closure ])
  | "caml_static_release_bytecode" -> return unit
  | "caml_dynlink_open_lib" | "caml_dynlink_lookup_symbol" | "caml_dynlink_add_primitive" ->
    Some (Raise (failure c "dynamic loading of C libraries isn't supported"))
  | "caml_dynlink_get_current_libs" -> return (Layout.atom 0)
  | "caml_dynlink_close_lib" -> return unit
  (* Domains and atomics: one domain *)
  | "caml_domain_dls_compare_and_set" ->
    if c.memory.read_word Layout.dls_word = arg 0
    then (
      c.memory.write_word Layout.dls_word (arg 1);
      return (bool true))
    else return (bool false)
  | "caml_ml_domain_id" | "caml_ml_domain_index" -> return (val_int 0)
  | "caml_recommended_domain_count" | "caml_domain_count" -> return (val_int 1)
  | "caml_ml_domain_cpu_relax" -> return unit
  | "caml_atomic_load" -> return (field c (arg 0) 0)
  | "caml_atomic_exchange" ->
    let old = field c (arg 0) 0 in
    set_field c (arg 0) 0 (arg 1);
    return old
  | "caml_atomic_cas" ->
    if field c (arg 0) 0 = arg 1
    then (
      set_field c (arg 0) 0 (arg 2);
      return (bool true))
    else return (bool false)
  | "caml_atomic_fetch_add" ->
    let old = field c (arg 0) 0 in
    set_field c (arg 0) 0 (val_int (int old + iarg 1));
    return old
  | "caml_atomic_make_contended" -> return (alloc c ~tag:0 [ arg 0 ])
  (* Weak arrays and ephemerons, held strongly *)
  | "caml_weak_create" | "caml_ephe_create" ->
    let n = iarg 0 in
    return (alloc c ~tag:0 (unit :: ephe_none :: List.init n ~f:(fun _ -> ephe_none)))
  | "caml_weak_set" | "caml_ephe_set_key" ->
    let v =
      if String.equal name "caml_ephe_set_key"
      then arg 2
      else if Layout.is_int (arg 2)
      then ephe_none
      else field c (arg 2) 0
    in
    set_field c (arg 0) (ephe_first_key + iarg 1) v;
    return unit
  | "caml_ephe_unset_key" ->
    set_field c (arg 0) (ephe_first_key + iarg 1) ephe_none;
    return unit
  | "caml_weak_get" | "caml_weak_get_copy" | "caml_ephe_get_key" | "caml_ephe_get_key_copy" ->
    return (ephe_get c (arg 0) (ephe_first_key + iarg 1))
  | "caml_weak_check" | "caml_ephe_check_key" ->
    return (bool (field c (arg 0) (ephe_first_key + iarg 1) <> ephe_none))
  | "caml_weak_blit" | "caml_ephe_blit_key" ->
    let len = iarg 4 in
    let values = List.init len ~f:(fun k -> field c (arg 0) (ephe_first_key + iarg 1 + k)) in
    List.iteri values ~f:(fun k v -> set_field c (arg 2) (ephe_first_key + iarg 3 + k) v);
    return unit
  | "caml_ephe_set_data" ->
    set_field c (arg 0) 1 (arg 1);
    return unit
  | "caml_ephe_unset_data" ->
    set_field c (arg 0) 1 ephe_none;
    return unit
  | "caml_ephe_get_data" | "caml_ephe_get_data_copy" -> return (ephe_get c (arg 0) 1)
  | "caml_ephe_check_data" -> return (bool (field c (arg 0) 1 <> ephe_none))
  | "caml_ephe_blit_data" ->
    set_field c (arg 1) 1 (field c (arg 0) 1);
    return unit
  (* Finalisers never run: nothing is ever finalised early, which is allowed. *)
  | "caml_final_register" | "caml_final_register_called_without_value" | "caml_final_release" ->
    return unit
  (* Lazy, Obj *)
  | "caml_lazy_make_forward" -> return (alloc c ~tag:250 [ arg 0 ])
  | "caml_lazy_read_result" ->
    let v = arg 0 in
    return (if is_block v && tag c v = 250 then field c v 0 else v)
  | "caml_obj_raw_field" -> return (field c (arg 0) (iarg 1))
  | "caml_obj_set_raw_field" ->
    set_field c (arg 0) (iarg 1) (arg 2);
    return unit
  | "caml_obj_add_offset" -> return ((arg 0 + int (arg 1)) land Layout.mask32)
  | "caml_obj_compare_and_swap" ->
    if field c (arg 0) (iarg 1) = arg 2
    then (
      set_field c (arg 0) (iarg 1) (arg 3);
      return (bool true))
    else return (bool false)
  | "caml_obj_is_shared" -> return (bool true)
  | "caml_get_public_method" -> return (public_method c (arg 0) (arg 1))
  | "caml_int_as_pointer" -> return ((arg 0 - 1) land Layout.mask32)
  (* GC and runtime: little to say *)
  | "caml_gc_get" ->
    return (alloc c ~tag:0 (List.init 11 ~f:(fun _ -> val_int 0)))
  | "caml_gc_set" | "caml_gc_tweak_set" | "caml_ml_gc_ramp_up" | "caml_ml_gc_ramp_down" -> return unit
  | "caml_gc_stat" | "caml_gc_quick_stat" ->
    return
      (alloc c ~tag:0 (List.init 4 ~f:(fun _ -> float c 0.) @ List.init 13 ~f:(fun _ -> val_int 0)))
  | "caml_gc_tweak_list_active" -> return (val_int 0)
  | "caml_get_minor_free" -> return (val_int 0)
  | "caml_memprof_start" | "caml_memprof_stop" | "caml_memprof_discard" -> return unit
  | "caml_memprof_is_sampling" -> return (bool false)
  | "caml_ml_runtime_warnings_enabled" -> return (bool false)
  | "caml_ml_enable_runtime_warnings" -> return unit
  | "caml_ml_debug_info_status" -> return (val_int 0)
  | "caml_runtime_variant" -> return (string c "")
  | "caml_runtime_parameters" -> return (string c "")
  | "caml_install_signal_handler" -> return (val_int 0)
  | "caml_sys_convert_signal_number" | "caml_sys_rev_convert_signal_number" -> return (arg 0)
  | "caml_terminfo_rows" -> return (val_int 24)
  | "caml_xdg_defaults" -> return (val_int 0)
  | "caml_ml_runtime_events_are_active" -> return (bool false)
  | "caml_set_parser_trace" -> return (bool false)
  | "caml_zstd_initialize" -> return (bool false) (* no compressed marshalling *)
  | "caml_restore_raw_backtrace" -> return unit (* we keep no backtraces *)
  | "caml_raw_backtrace_length" -> return (val_int 0)
  | "caml_convert_raw_backtrace" -> return (Layout.atom 0)
  | "caml_get_current_callstack" -> return (Layout.atom 0)
  | "caml_reset_afl_instrumentation" -> return unit
  | "caml_ml_runtime_events_start" | "caml_ml_runtime_events_pause"
  | "caml_ml_runtime_events_resume" -> return unit
  | "caml_sys_system_command" -> return (val_int 127)
  (* ocamlyacc and ocamllex's automata *)
  | "caml_parse_engine" ->
    let m = { Engines.read_word = c.memory.read_word; write_word = c.memory.write_word } in
    return (Engines.parse_engine m ~tables:(arg 0) ~env:(arg 1) ~cmd:(iarg 2) ~arg:(arg 3))
  | "caml_lex_engine" | "caml_new_lex_engine" ->
    let m = { Engines.read_word = c.memory.read_word; write_word = c.memory.write_word } in
    (match
       Engines.lex_engine
         ?tables:c.tables
         m
         ~new_:(String.equal name "caml_new_lex_engine")
         ~tbl:(arg 0)
         ~start_state:(iarg 1)
         ~lexbuf:(arg 2)
     with
     | v -> return v
     | exception Engines.Failure_lexing_empty_token ->
       Some (Raise (failure c "lexing: empty token")))
  | _ -> None
;;

let run ~(output : output) ~environment ?(system = no_system) ?image c name (args : int list) =
  let arg n = List.nth_exn args n in
  let iarg n = int (arg n) in
  let return v = Return v in
  let compare_with ~total f =
    match Compare.compare c ~total (arg 0) (arg 1) with
    | r -> return (f r)
    | exception Compare.Invalid msg -> Raise (invalid_argument c msg)
  in
  match name with
  | "caml_register_named_value" ->
    let pair = alloc c ~tag:0 [ arg 0; arg 1 ] in
    let cell = alloc c ~tag:0 [ pair; c.memory.read_word Layout.named_values_word ] in
    c.memory.write_word Layout.named_values_word cell;
    return unit
  (* Effects *)
  | "caml_alloc_stack" ->
    (match
       List.find
         (List.init c.layout.fiber_slots ~f:(Layout.fiber_record c.layout))
         ~f:(fun r ->
         c.memory.read_word (r + Layout.record_live) = 0)
     with
     | None -> Raise (predefined c 0) (* Out_of_memory *)
     | Some r ->
       let write n v = c.memory.write_word (r + n) (v land Layout.mask32) in
       write Layout.record_handle_value (arg 0);
       write Layout.record_handle_exn (arg 1);
       write Layout.record_handle_effect (arg 2);
       write Layout.record_parent null_stack;
       (* An empty stack holds just the trap offset that RESUME restores. *)
       c.memory.write_word (r - 1) (val_int 1);
       write Layout.record_sp (r - 1);
       write Layout.record_live 1;
       return (Layout.stack_handle ~record:r))
  | "caml_continuation_use_noexc" -> return (continuation_use c (arg 0))
  | "caml_continuation_use_and_update_handler_noexc" ->
    let stack = continuation_use c (arg 0) in
    if stack <> null_stack
    then (
      let r = record_of_handle (field c (arg 0) 1) in
      c.memory.write_word (r + Layout.record_handle_value) (arg 1);
      c.memory.write_word (r + Layout.record_handle_exn) (arg 2);
      c.memory.write_word (r + Layout.record_handle_effect) (arg 3));
    return stack
  | "caml_get_continuation_callstack" -> return (Layout.atom 0)
  (* Channels and output *)
  | "caml_ml_open_descriptor_in" | "caml_ml_open_descriptor_out" ->
    return (channel c ~fd:(iarg 0))
  | "caml_ml_out_channels_list" ->
    (* stdout and stderr, so flush_all makes as many calls as ocamlrun's. *)
    let cons hd tl = alloc c ~tag:0 [ hd; tl ] in
    let stderr = channel c ~fd:2 in
    let stdout = channel c ~fd:1 in
    return (cons stdout (cons stderr (val_int 0)))
  | "caml_ml_flush" ->
    output.flush ~fd:(channel_fd c (arg 0));
    return unit
  | "caml_ml_output" | "caml_ml_output_bytes" ->
    let s = string_value c (arg 1) in
    output.write ~fd:(channel_fd c (arg 0)) (String.sub s ~pos:(iarg 2) ~len:(iarg 3));
    return unit
  | "caml_ml_output_char" ->
    output.write
      ~fd:(channel_fd c (arg 0))
      (String.of_char (Char.of_int_exn (iarg 1 land 0xFF)));
    return unit
  (* Strings and bytes *)
  | "caml_ml_string_length" | "caml_ml_bytes_length" ->
    return (val_int (String.length (string_value c (arg 0))))
  | "caml_create_bytes" -> return (string c (String.make (iarg 0) '\000'))
  | "caml_string_of_bytes" | "caml_bytes_of_string" ->
    return (string c (string_value c (arg 0)))
  | "caml_blit_string" | "caml_blit_bytes" ->
    (* (src, src_pos, dst, dst_pos, len) *)
    let src = string_value c (arg 0) in
    let dst = Bytes.of_string (string_value c (arg 2)) in
    Bytes.From_string.blit ~src ~src_pos:(iarg 1) ~dst ~dst_pos:(iarg 3) ~len:(iarg 4);
    write_string c (arg 2) (Bytes.to_string dst);
    return unit
  | "caml_string_get" | "caml_bytes_get" ->
    let str = string_value c (arg 0)
    and i = iarg 1 in
    if i < 0 || i >= String.length str
    then Raise (invalid_argument c "index out of bounds")
    else return (val_int (Char.to_int str.[i]))
  | "caml_bytes_set" ->
    let b = Bytes.of_string (string_value c (arg 0))
    and i = iarg 1 in
    if i < 0 || i >= Bytes.length b
    then Raise (invalid_argument c "index out of bounds")
    else (
      Bytes.set b i (Char.of_int_exn (iarg 2 land 0xFF));
      write_string c (arg 0) (Bytes.to_string b);
      return unit)
  | "caml_fill_bytes" ->
    (* (bytes, ofs, len, char) *)
    let b = Bytes.of_string (string_value c (arg 0)) in
    Bytes.fill b ~pos:(iarg 1) ~len:(iarg 2) (Char.of_int_exn (iarg 3 land 0xFF));
    write_string c (arg 0) (Bytes.to_string b);
    return unit
  | "caml_format_int" -> return (string c (format_int (string_value c (arg 0)) (iarg 1)))
  (* Arrays (generic: float arrays are flat) and blocks *)
  | "caml_array_make" | "caml_make_vect" ->
    let n = iarg 0
    and init = arg 1 in
    if n < 0
    then Raise (invalid_argument c "Array.make")
    else if n = 0
    then return (Layout.atom 0)
    else if is_block init && tag c init = Layout.double_tag
    then (
      let lo = field c init 0
      and hi = field c init 1 in
      return
        (alloc c ~tag:double_array_tag (List.concat (List.init n ~f:(fun _ -> [ lo; hi ])))))
    else return (alloc c ~tag:0 (List.init n ~f:(fun _ -> init)))
  | "caml_array_get" | "caml_array_unsafe_get" | "caml_array_get_addr" ->
    let a = arg 0
    and i = iarg 1 in
    let length = if tag c a = double_array_tag then size c a / 2 else size c a in
    if (i < 0 || i >= length) && not (String.equal name "caml_array_unsafe_get")
    then Raise (invalid_argument c "index out of bounds")
    else if tag c a = double_array_tag
    then
      return (alloc c ~tag:Layout.double_tag [ field c a (2 * i); field c a ((2 * i) + 1) ])
    else return (field c a i)
  | "caml_array_set" | "caml_array_unsafe_set" | "caml_array_set_addr" ->
    let a = arg 0
    and i = iarg 1
    and v = arg 2 in
    let length = if tag c a = double_array_tag then size c a / 2 else size c a in
    if (i < 0 || i >= length) && not (String.equal name "caml_array_unsafe_set")
    then Raise (invalid_argument c "index out of bounds")
    else (
      if tag c a = double_array_tag
      then (
        set_field c a (2 * i) (field c v 0);
        set_field c a ((2 * i) + 1) (field c v 1))
      else set_field c a i v;
      return unit)
  (* Floats *)
  | "caml_floatarray_get" | "caml_floatarray_unsafe_get" ->
    let a = arg 0
    and i = iarg 1 in
    if (i < 0 || i >= size c a / 2) && String.equal name "caml_floatarray_get"
    then Raise (invalid_argument c "index out of bounds")
    else return (alloc c ~tag:Layout.double_tag [ field c a (2 * i); field c a ((2 * i) + 1) ])
  | "caml_floatarray_set" | "caml_floatarray_unsafe_set" ->
    let a = arg 0
    and i = iarg 1
    and v = arg 2 in
    if (i < 0 || i >= size c a / 2) && String.equal name "caml_floatarray_set"
    then Raise (invalid_argument c "index out of bounds")
    else (
      set_field c a (2 * i) (field c v 0);
      set_field c a ((2 * i) + 1) (field c v 1);
      return unit)
  | "caml_add_float" -> return (float c (Float.( + ) (float_value c (arg 0)) (float_value c (arg 1))))
  | "caml_sub_float" -> return (float c (Float.( - ) (float_value c (arg 0)) (float_value c (arg 1))))
  | "caml_mul_float" -> return (float c (Float.( * ) (float_value c (arg 0)) (float_value c (arg 1))))
  | "caml_div_float" -> return (float c (Float.( / ) (float_value c (arg 0)) (float_value c (arg 1))))
  | "caml_neg_float" -> return (float c (Float.neg (float_value c (arg 0))))
  | "caml_float_of_int" -> return (float c (Float.of_int (iarg 0)))
  | "caml_int_of_float" ->
    (* C's (intnat) cast, then Val_long: keep the low 31 bits. *)
    return (val_intnat (Float.to_int (float_value c (arg 0)) land Layout.mask32))
  | "caml_eq_float" -> return (bool (Float.( = ) (float_value c (arg 0)) (float_value c (arg 1))))
  | "caml_neq_float" -> return (bool (Float.( <> ) (float_value c (arg 0)) (float_value c (arg 1))))
  | "caml_lt_float" -> return (bool (Float.( < ) (float_value c (arg 0)) (float_value c (arg 1))))
  | "caml_le_float" -> return (bool (Float.( <= ) (float_value c (arg 0)) (float_value c (arg 1))))
  | "caml_gt_float" -> return (bool (Float.( > ) (float_value c (arg 0)) (float_value c (arg 1))))
  | "caml_ge_float" -> return (bool (Float.( >= ) (float_value c (arg 0)) (float_value c (arg 1))))
  | "caml_format_float" -> return (string c (format_float (string_value c (arg 0)) (float_value c (arg 1))))
  | "caml_obj_dup" ->
    let v = arg 0 in
    let n = size c v in
    if n = 0 then return v else return (alloc c ~tag:(tag c v) (List.init n ~f:(field c v)))
  (* Single-domain atomics and domain-local storage *)
  | "caml_atomic_load_field" -> return (field c (arg 0) (iarg 1))
  | "caml_atomic_fetch_add_field" ->
    let old = field c (arg 0) (iarg 1) in
    set_field c (arg 0) (iarg 1) (val_int (int old + iarg 2));
    return old
  | "caml_atomic_cas_field" ->
    if field c (arg 0) (iarg 1) = arg 2
    then (
      set_field c (arg 0) (iarg 1) (arg 3);
      return (bool true))
    else return (bool false)
  | "caml_atomic_exchange_field" ->
    let old = field c (arg 0) (iarg 1) in
    set_field c (arg 0) (iarg 1) (arg 2);
    return old
  | "caml_domain_dls_get" -> return (c.memory.read_word Layout.dls_word)
  | "caml_domain_dls_set" ->
    c.memory.write_word Layout.dls_word (arg 0);
    return unit
  (* Comparison and hashing *)
  | "caml_compare" | "caml_string_compare" ->
    compare_with ~total:true (fun r -> val_int (if r < 0 then -1 else if r > 0 then 1 else 0))
  | "caml_equal" | "caml_string_equal" -> compare_with ~total:false (fun r -> bool (r = 0))
  | "caml_notequal" | "caml_string_notequal" ->
    compare_with ~total:false (fun r -> bool (r <> 0))
  | "caml_lessthan" | "caml_string_lessthan" ->
    compare_with ~total:false (fun r -> bool (r < 0 && r <> Compare.unordered))
  | "caml_lessequal" | "caml_string_lessequal" ->
    compare_with ~total:false (fun r -> bool (r <= 0 && r <> Compare.unordered))
  | "caml_greaterthan" | "caml_string_greaterthan" ->
    compare_with ~total:false (fun r -> bool (r > 0))
  | "caml_greaterequal" | "caml_string_greaterequal" ->
    compare_with ~total:false (fun r -> bool (r >= 0))
  | "caml_int_compare" -> return (val_int (Int.compare (iarg 0) (iarg 1)))
  | "caml_hash" -> return (Hash.hash c ~count:(iarg 0) ~limit:(iarg 1) ~seed:(iarg 2) (arg 3))
  (* Boxed integers *)
  | "caml_int64_float_of_bits" ->
    return (alloc c ~tag:Layout.double_tag [ field c (arg 0) 1; field c (arg 0) 2 ])
  | "caml_sys_exit" -> Exit (iarg 0)
  (* Obj and let rec (runtime/obj.c) *)
  | "caml_obj_tag" ->
    let v = arg 0 in
    return (val_int (if Layout.is_int v then 1000 else if Layout.is_code_pointer v then 1001 else tag c v))
  | "caml_obj_block" ->
    (* caml_alloc: an atom when empty; fields () when scanned, else 0.
       Custom blocks, empty strings and closures without room for their
       closure info are refused, as in runtime/obj.c. *)
    let t = iarg 0
    and n = iarg 1 in
    if t = Layout.custom_tag
       || (t = Layout.string_tag && n = 0)
       || (t = Layout.closure_tag && n < 2)
    then Raise (invalid_argument c "Obj.new_block")
    else if n = 0
    then return (Layout.atom t)
    else (
      let fields = List.init n ~f:(fun _ -> if t < Layout.no_scan_tag then unit else 0) in
      let fields =
        if t = Layout.closure_tag
        then List.mapi fields ~f:(fun i x -> if i = 1 then Layout.closinfo ~arity:0 ~delta:2 else x)
        else fields
      in
      return (alloc c ~tag:t fields))
  | "caml_obj_with_tag" ->
    let v = arg 1 in
    let n = size c v in
    if n = 0 then return (Layout.atom (iarg 0)) else return (alloc c ~tag:(iarg 0) (List.init n ~f:(field c v)))
  | "caml_alloc_dummy" ->
    let n = iarg 0 in
    return (if n = 0 then Layout.atom 0 else alloc c ~tag:0 (List.init n ~f:(fun _ -> unit)))
  | "caml_alloc_dummy_float" ->
    let n = 2 * iarg 0 in
    return (if n = 0 then Layout.atom 0 else alloc c ~tag:0 (List.init n ~f:(fun _ -> unit)))
  | "caml_alloc_dummy_lazy" -> return (alloc c ~tag:0 [ unit ])
  | "caml_update_dummy" ->
    (* Give the dummy the new value's tag and contents. *)
    let dummy = arg 0
    and v = arg 1 in
    if size c dummy > 0
    then (
      let n = size c v in
      c.memory.write_word (word_of dummy - 1) (Layout.header ~size:(size c dummy) ~tag:(tag c v));
      for i = 0 to n - 1 do
        set_field c dummy i (field c v i)
      done);
    return unit
  | "caml_update_dummy_lazy" ->
    let dummy = arg 0
    and v = arg 1 in
    let t = if Layout.is_int v then 1000 else tag c v in
    if t = 246 || t = 244 || t = 250 (* Lazy, Forcing, Forward *)
    then (
      c.memory.write_word (word_of dummy - 1) (Layout.header ~size:(size c dummy) ~tag:t);
      for i = 0 to size c v - 1 do
        set_field c dummy i (field c v i)
      done)
    else (
      set_field c dummy 0 v;
      c.memory.write_word (word_of dummy - 1) (Layout.header ~size:1 ~tag:250));
    return unit
  (* Lazy (runtime/obj.c): Lazy_tag 246, Forcing_tag 244, Forward_tag 250 *)
  | "caml_lazy_update_to_forcing" ->
    let v = arg 0 in
    if is_block v && tag c v = 246
    then (
      c.memory.write_word (word_of v - 1) (Layout.header ~size:(size c v) ~tag:244);
      return (val_int 0))
    else return (val_int 1)
  | "caml_lazy_reset_to_lazy" ->
    c.memory.write_word (word_of (arg 0) - 1) (Layout.header ~size:(size c (arg 0)) ~tag:246);
    return unit
  | "caml_lazy_update_to_forward" ->
    c.memory.write_word (word_of (arg 0) - 1) (Layout.header ~size:(size c (arg 0)) ~tag:250);
    return unit
  (* Array.blit and friends (runtime/array.c), flat float arrays included *)
  | "caml_array_blit" | "caml_floatarray_blit" | "caml_uniform_array_blit" ->
    (* (src, src_pos, dst, dst_pos, len), overlapping like memmove *)
    let src = arg 0
    and dst = arg 2 in
    let words = if tag c src = double_array_tag then 2 else 1 in
    let from = words * iarg 1
    and to_ = words * iarg 3
    and n = words * iarg 4 in
    let values = List.init n ~f:(fun k -> field c src (from + k)) in
    List.iteri values ~f:(fun k v -> set_field c dst (to_ + k) v);
    return unit
  | "caml_array_fill" | "caml_floatarray_fill" | "caml_uniform_array_fill" ->
    let a = arg 0 in
    let v = arg 3 in
    if tag c a = double_array_tag
    then
      for k = iarg 1 to iarg 1 + iarg 2 - 1 do
        set_field c a (2 * k) (field c v 0);
        set_field c a ((2 * k) + 1) (field c v 1)
      done
    else
      for k = iarg 1 to iarg 1 + iarg 2 - 1 do
        set_field c a k v
      done;
    return unit
  | "caml_array_sub" | "caml_floatarray_sub" | "caml_uniform_array_sub" ->
    let a = arg 0 in
    let words = if tag c a = double_array_tag then 2 else 1 in
    let n = words * iarg 2 in
    if n = 0
    then return (Layout.atom 0)
    else return (alloc c ~tag:(tag c a) (List.init n ~f:(fun k -> field c a ((words * iarg 1) + k))))
  | "caml_array_append" | "caml_floatarray_append" | "caml_uniform_array_append" ->
    let a = arg 0
    and b = arg 1 in
    let all = List.init (size c a) ~f:(field c a) @ List.init (size c b) ~f:(field c b) in
    let t = if size c a > 0 then tag c a else tag c b in
    if List.is_empty all then return (Layout.atom 0) else return (alloc c ~tag:t all)
  | "caml_array_concat" | "caml_floatarray_concat" | "caml_uniform_array_concat" ->
    (* A list of arrays. *)
    let rec arrays l = if Layout.is_int l then [] else field c l 0 :: arrays (field c l 1) in
    let arrays = arrays (arg 0) in
    let all = List.concat_map arrays ~f:(fun a -> List.init (size c a) ~f:(field c a)) in
    (match List.find arrays ~f:(fun a -> size c a > 0) with
     | None -> return (Layout.atom 0)
     | Some a -> return (alloc c ~tag:(tag c a) all))
  | "caml_array_of_uniform_array" ->
    (* Flatten an array of boxed floats; anything else is already right. *)
    let a = arg 0 in
    let n = size c a in
    if n > 0 && is_block (field c a 0) && tag c (field c a 0) = Layout.double_tag
    then
      return
        (alloc
           c
           ~tag:double_array_tag
           (List.concat_map (List.init n ~f:(field c a)) ~f:(fun v -> [ field c v 0; field c v 1 ])))
    else return a
  | "caml_md5_bytes" ->
    let str = string_value c (arg 0) in
    return (string c (Stdlib.Digest.substring str (iarg 1) (iarg 2)))
  | "caml_signbit_float" ->
    (* The sign bit itself, so -0. and -nan count as negative. *)
    return (bool Int64.(bits_of_float (float_value c (arg 0)) < 0L))
  (* Arrays of floats (flat), uninitialised *)
  | "caml_floatarray_create" | "caml_array_create_float" ->
    let n = iarg 0 in
    return
      (if n = 0 then Layout.atom 0 else alloc c ~tag:double_array_tag (List.init (2 * n) ~f:(fun _ -> 0)))
  (* Bigarrays and Random *)
  | "caml_ba_create" ->
    (* (kind, layout, dims): 1-D only *)
    let dims = arg 2 in
    if size c dims <> 1 then raise (Unsupported "caml_ba_create: more than one dimension");
    let length = int (field c dims 0) in
    if length < 0
    then Raise (invalid_argument c "Bigarray.create: negative dimension")
    else return (Bigarray.create c ~kind:(iarg 0) ~layout:(iarg 1) ~length)
  | "caml_ba_get_1" | "caml_ba_unsafe_get_1" ->
    let ba = arg 0 in
    let i = Bigarray.index c ba (iarg 1) in
    if i < 0 || i >= Bigarray.length c ba
    then Raise (invalid_argument c "index out of bounds")
    else return (Bigarray.get c ba i)
  | "caml_ba_set_1" | "caml_ba_unsafe_set_1" ->
    let ba = arg 0 in
    let i = Bigarray.index c ba (iarg 1) in
    if i < 0 || i >= Bigarray.length c ba
    then Raise (invalid_argument c "index out of bounds")
    else (
      Bigarray.set c ba i (arg 2);
      return unit)
  | "caml_ba_dim_1" -> return (val_int (Bigarray.length c (arg 0)))
  | "caml_ba_dim" -> return (val_int (Bigarray.length c (arg 0)))
  | "caml_ba_num_dims" -> return (val_int 1)
  | "caml_ba_kind" -> return (val_int (Bigarray.kind c (arg 0)))
  | "caml_ba_layout" -> return (val_int (Bigarray.layout c (arg 0)))
  | "caml_ba_blit" ->
    let src = arg 0
    and dst = arg 1 in
    let n = Bigarray.length c src * Bigarray.element_bytes (Bigarray.kind c src) in
    Bigarray.write c dst ~ofs:0 ~n:0 0L;
    for k = 0 to n - 1 do
      Bigarray.write c dst ~ofs:k ~n:1 (Bigarray.read c src ~ofs:k ~n:1)
    done;
    return unit
  | "caml_ba_sub" ->
    (* A view sharing the data (blits through it must land). *)
    let ba = arg 0 in
    let kind = Bigarray.kind c ba in
    let ofs = Bigarray.index c ba (iarg 1)
    and len = iarg 2 in
    if ofs < 0 || len < 0 || ofs + len > Bigarray.length c ba
    then Raise (invalid_argument c "Bigarray.Array1.sub: bad sub-array")
    else (
      let parent, byte_ofs = Bigarray.resolve c ba ~ofs:(ofs * Bigarray.element_bytes kind) in
      return
        (alloc
           c
           ~tag:0
           [ Layout.custom_bigarray_view
           ; val_int kind
           ; val_int (Bigarray.layout c ba)
           ; val_int len
           ; parent
           ; val_int byte_ofs
           ]))
  | "caml_ba_fill" ->
    let ba = arg 0 in
    for i = 0 to Bigarray.length c ba - 1 do
      Bigarray.set c ba i (arg 1)
    done;
    return unit
  | "caml_lxm_next" -> return (lxm_next c (arg 0))
  | "caml_md5_string" ->
    let str = string_value c (arg 0) in
    return (string c (Stdlib.Digest.substring str (iarg 1) (iarg 2)))
  | "caml_sys_random_seed" ->
    return (alloc c ~tag:0 (List.init 12 ~f:(fun _ -> val_int (Random.bits ()))))
  (* Bytes and strings as little-endian integers *)
  | "caml_string_get16" | "caml_bytes_get16" | "caml_string_get32" | "caml_bytes_get32"
  | "caml_string_get64" | "caml_bytes_get64" ->
    let n = if String.is_suffix name ~suffix:"16" then 2 else if String.is_suffix name ~suffix:"32" then 4 else 8 in
    (match bytes_get c (arg 0) ~pos:(iarg 1) ~n with
     | None -> Raise (invalid_argument c "index out of bounds")
     | Some x ->
       (match n with
        | 2 -> return (val_int (Int64.to_int_trunc x))
        | 4 -> return (int32 c ~id:Layout.custom_int32 (Int64.to_int_trunc x))
        | _ -> return (int64 c x)))
  | "caml_bytes_set16" | "caml_bytes_set32" | "caml_bytes_set64" ->
    let n = if String.is_suffix name ~suffix:"16" then 2 else if String.is_suffix name ~suffix:"32" then 4 else 8 in
    let x =
      match n with
      | 2 -> Int64.of_int (iarg 2)
      | 4 -> Int64.of_int (int32_value c (arg 2))
      | _ -> int64_value c (arg 2)
    in
    if bytes_set c (arg 0) ~pos:(iarg 1) ~n x
    then return unit
    else Raise (invalid_argument c "index out of bounds")
  | "caml_bswap16" ->
    let x = iarg 0 in
    return (val_int (((x land 0xFF) lsl 8) lor ((x lsr 8) land 0xFF)))
  | "caml_int32_bswap" | "caml_nativeint_bswap" ->
    let id = if String.equal name "caml_int32_bswap" then Layout.custom_int32 else Layout.custom_nativeint in
    let x = Stdlib.Int32.of_int (int32_value c (arg 0)) in
    let byte n = Stdlib.Int32.(logand (shift_right_logical x (8 * n)) 0xFFl) in
    let swapped =
      List.fold [ 0; 1; 2; 3 ] ~init:0l ~f:(fun acc n -> Stdlib.Int32.(logor (shift_left acc 8) (byte n)))
    in
    return (int32 c ~id (Stdlib.Int32.to_int swapped))
  | "caml_int64_bswap" ->
    let x = int64_value c (arg 0) in
    let byte n = Stdlib.Int64.(logand (shift_right_logical x (8 * n)) 0xFFL) in
    return
      (int64
         c
         (List.fold (List.init 8 ~f:Fn.id) ~init:0L ~f:(fun acc n ->
            Stdlib.Int64.(logor (shift_left acc 8) (byte n)))))
  (* Bigarrays of bytes as little-endian integers *)
  | "caml_ba_uint8_get16" | "caml_ba_uint8_get32" | "caml_ba_uint8_get64" ->
    let n = if String.is_suffix name ~suffix:"16" then 2 else if String.is_suffix name ~suffix:"32" then 4 else 8 in
    let ba = arg 0
    and i = iarg 1 in
    if i < 0 || i > Bigarray.length c ba - n
    then Raise (invalid_argument c "index out of bounds")
    else (
      let x = Bigarray.read c ba ~ofs:i ~n in
      match n with
      | 2 -> return (val_int (Int64.to_int_trunc x))
      | 4 -> return (int32 c ~id:Layout.custom_int32 (Int64.to_int_trunc x))
      | _ -> return (int64 c x))
  | "caml_ba_uint8_set16" | "caml_ba_uint8_set32" | "caml_ba_uint8_set64" ->
    let n = if String.is_suffix name ~suffix:"16" then 2 else if String.is_suffix name ~suffix:"32" then 4 else 8 in
    let ba = arg 0
    and i = iarg 1 in
    if i < 0 || i > Bigarray.length c ba - n
    then Raise (invalid_argument c "index out of bounds")
    else (
      let x =
        match n with
        | 2 -> Int64.of_int (iarg 2)
        | 4 -> Int64.of_int (int32_value c (arg 2))
        | _ -> int64_value c (arg 2)
      in
      Bigarray.write c ba ~ofs:i ~n x;
      return unit)
  (* Cstruct's C functions. The core copies and fills plain bigarrays itself;
     these are for views of them, and for boards without that. *)
  | "caml_blit_bigstring_to_bigstring" | "caml_blit_string_to_bigstring"
  | "caml_blit_bigstring_to_string" ->
    let src = arg 0
    and src_off = iarg 1
    and dst = arg 2
    and dst_off = iarg 3
    and len = iarg 4 in
    let from_string = String.equal name "caml_blit_string_to_bigstring"
    and to_bytes = String.equal name "caml_blit_bigstring_to_string" in
    let get k =
      let i = src_off + k in
      if from_string
      then (field c src (i / 4) lsr (8 * (i % 4))) land 0xFF
      else Int64.to_int_trunc (Bigarray.read c src ~ofs:i ~n:1)
    in
    (* Read everything first: the two may overlap. *)
    let bytes = List.init (Int.max 0 len) ~f:get in
    List.iteri bytes ~f:(fun k b ->
      if to_bytes
      then set_byte c dst (dst_off + k) b
      else Bigarray.write c dst ~ofs:(dst_off + k) ~n:1 (Int64.of_int b));
    return unit
  | "caml_fill_bigstring" ->
    let ba = arg 0
    and off = iarg 1 in
    for k = 0 to iarg 2 - 1 do
      Bigarray.write c ba ~ofs:(off + k) ~n:1 (Int64.of_int (iarg 3 land 0xFF))
    done;
    return unit
  | "caml_compare_bigstring" ->
    let get v off k = Int64.to_int_trunc (Bigarray.read c v ~ofs:(off + k) ~n:1) in
    let rec go k =
      if k >= iarg 4
      then 0
      else (
        match Int.compare (get (arg 0) (iarg 1) k) (get (arg 2) (iarg 3) k) with
        | 0 -> go (k + 1)
        | r -> r)
    in
    return (val_int (go 0))
  (* tcpip's Internet checksum (RFC 1071), of one Cstruct or of a list read
     as one run of bytes. A Cstruct is [ buffer; offset; length ]. *)
  | "mirage_tcpip_ones_complement_checksum" | "mirage_tcpip_ones_complement_checksum_list" ->
    let sum = ref 0
    and high = ref true in
    let add cstruct =
      let buffer = field c cstruct 0
      and off = int (field c cstruct 1) in
      for k = 0 to int (field c cstruct 2) - 1 do
        let byte = Int64.to_int_trunc (Bigarray.read c buffer ~ofs:(off + k) ~n:1) land 0xFF in
        sum := !sum + if !high then byte lsl 8 else byte;
        high := not !high
      done
    in
    let rec each l =
      if not (Layout.is_int l)
      then (
        add (field c l 0);
        each (field c l 1))
    in
    if String.is_suffix name ~suffix:"_list" then each (arg 0) else add (arg 0);
    while !sum > 0xFFFF do
      sum := (!sum land 0xFFFF) + (!sum lsr 16)
    done;
    return (val_int (lnot !sum land 0xFFFF))
  | "caml_check_alignment_bigstring" ->
    (* A bigarray's data is word aligned here. *)
    return (bool (iarg 1 % iarg 2 = 0))
  (* Single-domain runtime: GC statistics are zero, mutexes always free. *)
  | "caml_gc_minor_words" -> return (float c 0.)
  | "caml_gc_counters" ->
    let f () = float c 0. in
    let a = f () in
    let b = f () in
    let d = f () in
    return (alloc c ~tag:0 [ a; b; d ])
  | "caml_gc_full_major" | "caml_gc_minor" | "caml_gc_major" | "caml_gc_compaction"
  | "caml_gc_major_slice" ->
    return (val_int 0)
  | "caml_gc_tweak_get" -> return (val_int 0)
  | "caml_ml_set_buffered" ->
    set_field c (arg 0) 2 (arg 1);
    return unit
  | "caml_ml_is_buffered" -> return (field c (arg 0) 2)
  | "caml_ml_mutex_new" -> return (alloc c ~tag:Layout.custom_tag [ Layout.custom_mutex; val_int 0 ])
  | "caml_ml_mutex_lock" | "caml_ml_mutex_unlock" -> return unit
  | "caml_ml_mutex_try_lock" -> return (bool true)
  | "caml_ml_condition_new" -> return (alloc c ~tag:Layout.custom_tag [ Layout.custom_mutex; val_int 1 ])
  | "caml_ml_condition_signal" | "caml_ml_condition_broadcast" -> return unit
  | "caml_get_exception_raw_backtrace" -> return (Layout.atom 0)
  | "caml_record_backtrace" -> return unit
  | "caml_backtrace_status" -> return (bool false)
  | "caml_sys_argv" ->
    let exe = string c environment.executable_name in
    return (alloc c ~tag:0 [ exe ])
  | "caml_sys_temp_dir_name" -> return (string c "/tmp")
  (* Boxed integers. Int32 and Nativeint are both 32-bit here. *)
  | _ when Option.is_some (boxed_op name) ->
    let kind, op = Option.value_exn (boxed_op name) in
    boxed c ~kind op args
  (* Floats *)
  | "caml_float_compare" ->
    return (val_int (Float.compare (float_value c (arg 0)) (float_value c (arg 1))))
  | "caml_classify_float" ->
    (* FP_normal, FP_subnormal, FP_zero, FP_infinite, FP_nan *)
    return
      (val_int
         (match Float.classify (float_value c (arg 0)) with
          | Normal -> 0
          | Subnormal -> 1
          | Zero -> 2
          | Infinite -> 3
          | Nan -> 4))
  | "caml_frexp_float" ->
    let m, e = Stdlib.frexp (float_value c (arg 0)) in
    let m = float c m in
    return (alloc c ~tag:0 [ m; val_int e ])
  | "caml_modf_float" ->
    let f, i = Stdlib.modf (float_value c (arg 0)) in
    let f = float c f in
    let i = float c i in
    return (alloc c ~tag:0 [ f; i ])
  | "caml_ldexp_float" -> return (float c (Stdlib.ldexp (float_value c (arg 0)) (iarg 1)))
  | _ when Option.is_some (float_unary name) ->
    return (float c (Option.value_exn (float_unary name) (float_value c (arg 0))))
  | _ when Option.is_some (float_binary name) ->
    return
      (float
         c
         (Option.value_exn (float_binary name) (float_value c (arg 0)) (float_value c (arg 1))))
  | "caml_float_of_string" ->
    (match Stdlib.float_of_string_opt (string_value c (arg 0)) with
     | Some x -> return (float c x)
     | None -> Raise (failure c "float_of_string"))
  | "caml_int_of_string" ->
    (* OCaml syntax (0x, 0o, 0b, _, sign), into 31 bits as on 32-bit;
       unsigned hex/octal/binary literals below 2^31 wrap, as in C. *)
    let str = string_value c (arg 0) in
    (match Stdlib.int_of_string_opt str with
     | Some n when n >= Layout.min_int31 && n <= Layout.max_int31 -> return (val_int n)
     | Some n
       when String.is_prefix (String.lstrip str) ~prefix:"0" && n > 0 && n < 1 lsl 31 ->
       return (val_int (Layout.int_of_value ((n lsl 1) lor 1)))
     | _ -> Raise (failure c "int_of_string"))
  (* Sys: we are 32-bit, little-endian, Unix, bytecode. *)
  | "caml_sys_executable_name" -> return (string c environment.executable_name)
  | "caml_sys_proc_self_exe" ->
    return
      (Option.value_map environment.proc_self_exe ~default:none ~f:(fun p ->
         some c (string c p)))
  | "caml_sys_getenv" ->
    (match
       List.Assoc.find environment.getenv (string_value c (arg 0)) ~equal:String.equal
     with
     | Some v -> return (string c v)
     | None -> Raise (not_found c))
  | "caml_sys_get_config" ->
    (* (os_type, word_size, big_endian) *)
    let os_type = string c "Unix" in
    return (alloc c ~tag:0 [ os_type; val_int 32; bool false ])
  | "caml_sys_const_backend_type" -> return (val_int 1) (* Bytecode *)
  | "caml_sys_const_big_endian" -> return (bool false)
  | "caml_sys_const_word_size" -> return (val_int 32)
  | "caml_sys_const_int_size" -> return (val_int 31)
  | "caml_sys_const_max_wosize" -> return (val_int ((1 lsl 22) - 1))
  | "caml_sys_const_ostype_unix" -> return (bool true)
  | "caml_sys_const_ostype_win32" | "caml_sys_const_ostype_cygwin" -> return (bool false)
  | "caml_sys_io_buffer_size" -> return (val_int 65536)
  | _ ->
    (match
       Option.bind image ~f:(fun image ->
         (* The host's file system fails as OCaml's does: Sys_error. *)
         try run_more ~output ~environment ~system ~image c name args with
         | Stdlib.Sys_error msg -> Some (Raise (sys_error c msg)))
     with
     | Some r -> r
     | None -> raise (Unsupported name))
;;

(* The arguments of the C call at [pc]: accu, then the stack from [sp]. *)
(* The primitive a C_CALL at [pc] calls, if any. *)
let primitive_name (image : Image.t) pc =
  match List.Assoc.find image.primitive_at pc ~equal:Int.equal with
  | Some name -> Some name
  | None -> Hashtbl.find State.primitives_at pc
;;

(* A code word: the image's, or code the toplevel compiled since. *)
let code_at (image : Image.t) pc =
  if pc < Array.length image.code
  then image.code.(pc)
  else Option.value (Hashtbl.find State.code pc) ~default:(-1)
;;

let arguments ~(image : Image.t) ~memory ~pc ~accu ~sp =
  let nargs =
    match Opcode.of_int (code_at image pc) with
    | Some C_CALL1 -> 1
    | Some C_CALL2 -> 2
    | Some C_CALL3 -> 3
    | Some C_CALL4 -> 4
    | Some C_CALL5 -> 5
    | Some C_CALLN -> code_at image (pc + 1)
    | _ -> failwith (Printf.sprintf "host call at pc %d: not a C_CALL" pc)
  in
  accu :: List.init (nargs - 1) ~f:(fun n -> memory.read_word (sp + n))
;;

(* Run the host call the core is waiting on. [reserved] is the number of heap
   words the core has reserved for it. Returns the result and the new heap
   pointer. *)
let handle
  ?(environment = board_environment)
  ?system
  ?collections
  ~image
  ~memory
  ~output
  ~globals
  ~pc
  ~accu
  ~sp
  ~heap
  ~reserved
  ()
  =
  let name () =
    match List.Assoc.find image.Image.primitive_at pc ~equal:Int.equal with
    | Some name -> name
    | None when Hashtbl.mem State.primitives_at pc -> Hashtbl.find_exn State.primitives_at pc
    | None -> failwith (Printf.sprintf "host call at pc %d: no primitive recorded" pc)
  in
  (* The lexer tables are only kept by a caller that says when the collector
     has run. *)
  let tables =
    Option.map collections ~f:(fun collections ->
      Engines.Lexer_tables.sync State.tables ~collections;
      State.tables)
  in
  let c =
    { memory; start = heap; heap; limit = heap + reserved; globals; layout = image.Image.layout; tables }
  in
  let effect_call () =
    match Opcode.of_int (code_at image pc) with
    | Some PERFORM -> Some (fun () -> Raise (unhandled_effect c accu))
    | Some (RESUME | RESUMETERM) ->
      Some (fun () -> Raise (named_exception c "Effect.Continuation_already_resumed"))
    | Some REPERFORMTERM ->
      (* Effect.Unhandled raised in the continuation: the exception goes to
         sp[0] (the continuation's slot) and the stack is the result. *)
      Some
        (fun () ->
          let exn = unhandled_effect c accu in
          let cont = memory.read_word sp in
          let stack = continuation_use c cont in
          if stack = null_stack
          then Raise (named_exception c "Effect.Continuation_already_resumed")
          else (
            memory.write_word sp exn;
            Return stack))
    | _ -> None
  in
  let call () =
    match effect_call () with
    | Some f -> f ()
    | None ->
      run ~output ~environment ?system ~image c (name ()) (arguments ~image ~memory ~pc ~accu ~sp)
  in
  match call () with
  | result -> result, c.heap
  (* At least double the reservation: a call that allocates in several
     steps would otherwise fail once per step. *)
  | exception Need words -> Retry (Int.max words (2 * reserved)), heap
;;

(* The message for an uncaught exception, as runtime/printexc.c's
   caml_format_exception: the constructor's name and its int or string
   arguments ("_" for anything else). Match_failure, Assert_failure and
   Undefined_recursive_module (global slots 7, 10, 11) show their tuple. *)
let format_exception ~(memory : memory) ~globals exn =
  let c = { memory; start = 0; heap = 0; limit = 0; globals; layout = Layout.bram; tables = None } in
  let name constructor = string_value c (field c constructor 0) in
  if tag c exn <> 0
  then name exn
  else (
    let constructor = field c exn 0 in
    let special = List.exists [ 7; 10; 11 ] ~f:(fun slot -> predefined c slot = constructor) in
    let bucket, start =
      let arg = field c exn 1 in
      if size c exn = 2 && special && is_block arg && tag c arg = 0 then arg, 0 else exn, 1
    in
    let args =
      List.init (size c bucket - start) ~f:(fun i ->
        let v = field c bucket (start + i) in
        if not (is_block v)
        then Int.to_string (int v)
        else if tag c v = Layout.string_tag
        then "\"" ^ string_value c v ^ "\""
        else "_")
    in
    name constructor ^ "(" ^ String.concat ~sep:", " args ^ ")")
;;
