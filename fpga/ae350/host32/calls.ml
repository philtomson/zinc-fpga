(* Host calls for a program on the machine, as in host/host_calls.ml, with the
   machine's words as int32: the same functions, ported. Memory is the machine's
   data memory, by word address, through the link. *)

open Link_io
open Link

let val_int n = Int32.(logor (shift_left (of_int n) 1) 1l)
let int_of v = Int32.to_int (Int32.shift_right v 1)            (* sign-extends the 31 bits *)
let unit = val_int 0
let word_of v = Int32.to_int (Int32.shift_right_logical v 2)  (* a pointer's word address *)
let pointer ~word = Int32.of_int (word * 4)

let header ~size ~tag = Int32.of_int ((size lsl 10) lor tag)
let double_tag = 253
let custom_tag = 255
let custom_channel = val_int (Char.code 'c')

(* One host call: the heap may grow from [start] to [limit]. *)
type call = { start : int; mutable heap : int; limit : int; globals : int32 }

exception Need of int

let none = val_int 0

let alloc c ~tag fields =
  let size = List.length fields in
  if c.heap + 1 + size > c.limit then raise (Need (c.heap + 1 + size - c.start));
  let block = c.heap in
  poke block (header ~size ~tag);
  List.iteri (fun n v -> poke (block + 1 + n) v) fields;
  c.heap <- block + 1 + size;
  pointer ~word:(block + 1)

let field v n = peek (word_of v + n)

(* A string's bytes: its words, little-endian, the last byte counting the padding. *)
let string_value v =
  let w = word_of v in
  let size = Int32.to_int (Int32.shift_right_logical (peek (w - 1)) 10) in
  let words = Array.init size (fun n -> peek (w + n)) in
  let byte n = Int32.to_int (Int32.shift_right_logical words.(n / 4) (8 * (n mod 4))) land 0xFF in
  let padding = byte ((size * 4) - 1) in
  String.init ((size * 4) - 1 - padding) (fun n -> Char.chr (byte n))

let string_tag = 252

(* A string block: its bytes little-endian in words, the last byte counting the padding. *)
let string c s =
  let len = String.length s in
  let wosize = (len + 4) / 4 in
  let byte n = if n < len then Char.code s.[n] else if n = (wosize * 4) - 1 then (wosize * 4) - 1 - len else 0 in
  let word k =
    let b j = Int32.of_int (byte ((4 * k) + j)) in
    Int32.(logor (b 0) (logor (shift_left (b 1) 8) (logor (shift_left (b 2) 16) (shift_left (b 3) 24)))) in
  alloc c ~tag:string_tag (List.init wosize word)

(* Overwrite a string block's body in place with [s]'s (same length). *)
let write_string v s =
  let len = String.length s in
  let wosize = (len + 4) / 4 in
  let byte n = if n < len then Char.code s.[n] else if n = (wosize * 4) - 1 then (wosize * 4) - 1 - len else 0 in
  for k = 0 to wosize - 1 do
    let b j = Int32.of_int (byte ((4 * k) + j)) in
    poke (word_of v + k)
      Int32.(logor (b 0) (logor (shift_left (b 1) 8) (logor (shift_left (b 2) 16) (shift_left (b 3) 24))))
  done


(* A string block's bytes, one word at a time (no copy of the whole string). *)
let str_length v =
  let size = Int32.to_int (Int32.shift_right_logical (peek (word_of v - 1)) 10) in
  let last = Int32.to_int (Int32.shift_right_logical (peek (word_of v + size - 1)) 24) in
  (size * 4) - 1 - last
let byte_at v i =
  Int32.to_int (Int32.logand (Int32.shift_right_logical (peek (word_of v + (i / 4))) (8 * (i mod 4))) 0xFFl)
let set_byte v i b =
  let a = word_of v + (i / 4) and sh = 8 * (i mod 4) in
  let w = peek a in
  poke a (Int32.logor (Int32.logand w (Int32.lognot (Int32.shift_left 0xFFl sh))) (Int32.shift_left (Int32.of_int b) sh))

(* A predefined exception, from its global slot (ocamlc's predef numbering:
   1 Sys_error, 2 Failure, 3 Invalid_argument, 4 End_of_file, 5 Division_by_zero, 6 Not_found). *)
let predefined c slot = peek (word_of c.globals + slot)
let not_found c = predefined c 6
let end_of_file c = predefined c 4
let exn_with c slot msg = let msg = string c msg in alloc c ~tag:0 [ predefined c slot; msg ]
let failure c msg = exn_with c 2 msg
let invalid_argument c msg = exn_with c 3 msg
let sys_error c msg = exn_with c 1 msg

(* Floats: double blocks, two words, low first. *)
let u64 w = Int64.logand (Int64.of_int32 w) 0xFFFF_FFFFL
let float_value v =
  Int64.float_of_bits (Int64.logor (u64 (field v 0)) (Int64.shift_left (u64 (field v 1)) 32))
let float c x =
  let bits = Int64.bits_of_float x in
  alloc c ~tag:double_tag [ Int64.to_int32 bits; Int64.to_int32 (Int64.shift_right_logical bits 32) ]

(* A C format such as "%g", "%.12g" or "%f". *)
let format_float fmt x = Printf.sprintf (Scanf.format_from_string fmt "%f") x

(* OCaml's format string ("%d", "%5x", "%-3u") applied to a 32-bit word, as a 32-bit C runtime
   would: Printf's int32 conversions (%ld, %lx, %lu) give the unsigned views. *)
(* A C length modifier already in [fmt] (l, L, n) is dropped, as runtime/ints.c does. *)
let strip_length fmt =
  let k = String.length fmt - 1 in
  let body = String.concat "" (List.map (String.make 1) (List.filter (fun ch -> ch <> 'l' && ch <> 'L' && ch <> 'n') (List.init k (String.get fmt)))) in
  body, fmt.[k]

let format_word fmt (n : int32) =
  let body, conv = strip_length fmt in
  let fmt = body ^ "l" ^ String.make 1 conv in
  Printf.sprintf (Scanf.format_from_string fmt "%ld") n

let channel c ~fd = alloc c ~tag:custom_tag [ custom_channel; val_int fd; val_int 1 ]
let channel_fd chan = int_of (field chan 1)

let write_out s =
  String.iter (fun ch -> if ch = '\n' then uart_put 13; uart_put (Char.code ch)) s

type result =
  | Return of int32
  | Raise of int32  (* an exception value *)
  | Exit of int

exception Unsupported of string


(* More value helpers (mlvalues.h, layout.ml). *)
let is_int v = Int32.logand v 1l = 1l
let is_block v = (not (is_int v)) && Int32.compare v 0l >= 0     (* not an int, not a code pointer *)
let header_of v = peek (word_of v - 1)
let tag_of v = Int32.to_int (Int32.logand (header_of v) 0xFFl)
let size_of v = Int32.to_int (Int32.shift_right_logical (header_of v) 10)
let set_field v n x = poke (word_of v + n) x
let atom i = pointer ~word:(3 + i + 1)
let closure_tag = 247
let infix_tag = 249
let no_scan_tag = 251
let double_array_tag = 254
let custom_int64 = val_int (Char.code 'j')
let custom_int32 = val_int (Char.code 'i')
let custom_nativeint = val_int (Char.code 'n')
let closinfo ~arity ~delta = Int32.of_int ((arity lsl 24) + (delta lsl 1) + 1)
let bool b = val_int (Bool.to_int b)

let int64_value v =
  Int64.logor (u64 (field v 1)) (Int64.shift_left (u64 (field v 2)) 32)
let int64 c n =
  alloc c ~tag:custom_tag [ custom_int64; Int64.to_int32 n; Int64.to_int32 (Int64.shift_right_logical n 32) ]
let int32_box c ~id n = alloc c ~tag:custom_tag [ id; n ]

(* A float array's i-th element. *)
let float_at v i =
  Int64.float_of_bits (Int64.logor (u64 (field v (2 * i))) (Int64.shift_left (u64 (field v ((2 * i) + 1))) 32))

(* caml_compare and the (in)equalities: runtime/compare.c on the values in memory. *)
module Compare = struct
  let unordered = min_int
  exception Result of int
  exception Invalid of string

  let sign n = if n < 0 then -1 else if n > 0 then 1 else 0

  let compare ~total v1 v2 =
    let stack = ref [] in
    let rec go v1 v2 =
      if Int32.equal v1 v2 && total then next ()
      else if not (is_block v1) then
        if Int32.equal v1 v2 then next ()
        else if not (is_block v2) then raise (Result (Int32.compare v1 v2 |> sign))
        else raise (Result (-1))
      else if not (is_block v2) then raise (Result 1)
      else begin
        let t1 = tag_of v1 and t2 = tag_of v2 in
        let norm t = if t = infix_tag then closure_tag else t in
        if norm t1 <> norm t2 then raise (Result (sign (norm t1 - norm t2)))
        else if t1 = string_tag then begin
          let r = String.compare (string_value v1) (string_value v2) in
          if r <> 0 then raise (Result (sign r)) else next ()
        end else if t1 = double_tag then (compare_floats (float_value v1) (float_value v2); next ())
        else if t1 = double_array_tag then begin
          let n1 = size_of v1 / 2 and n2 = size_of v2 / 2 in
          if n1 <> n2 then raise (Result (sign (n1 - n2)));
          for i = 0 to n1 - 1 do compare_floats (float_at v1 i) (float_at v2 i) done;
          next ()
        end
        else if t1 = closure_tag || t1 = infix_tag then raise (Invalid "compare: functional value")
        else if t1 = no_scan_tag then raise (Invalid "compare: abstract value")
        else if t1 = 245 then raise (Invalid "compare: continuation value")
        else if t1 = custom_tag then begin
          let id1 = field v1 0 and id2 = field v2 0 in
          if not (Int32.equal id1 id2) then raise (Result (if Int32.compare id1 id2 < 0 then -1 else 1));
          let r =
            if Int32.equal id1 custom_int64 then Int64.compare (int64_value v1) (int64_value v2)
            else if Int32.equal id1 custom_int32 || Int32.equal id1 custom_nativeint
            then Int32.compare (field v1 1) (field v2 1)
            else raise (Invalid "compare: custom block")
          in
          if r <> 0 then raise (Result (sign r)) else next ()
        end else begin
          let s1 = size_of v1 and s2 = size_of v2 in
          if s1 <> s2 then raise (Result (sign (s1 - s2)))
          else if s1 = 0 then next ()
          else begin
            if s1 > 1 then stack := (v1, v2, 1, s1) :: !stack;
            go (field v1 0) (field v2 0)
          end
        end
      end
    and compare_floats d1 d2 =
      if d1 < d2 then raise (Result (-1))
      else if d1 > d2 then raise (Result 1)
      else if d1 <> d2 then
        if not total then raise (Result unordered)
        else if d1 = d1 then raise (Result 1)
        else if d2 = d2 then raise (Result (-1))
    and next () =
      match !stack with
      | [] -> raise (Result 0)
      | (a, b, i, n) :: rest ->
        stack := if i + 1 < n then (a, b, i + 1, n) :: rest else rest;
        go (field a i) (field b i)
    in
    try go v1 v2 with Result r -> r
end

(* Bytes and strings as little-endian integers: n bytes at pos, or None out of bounds. *)
let bytes_get v ~pos ~n =
  if pos < 0 || pos + n > str_length v then None
  else begin
    let x = ref 0L in
    for k = n - 1 downto 0 do x := Int64.logor (Int64.shift_left !x 8) (Int64.of_int (byte_at v (pos + k))) done;
    Some !x
  end

let bytes_set v ~pos ~n x =
  if pos < 0 || pos + n > str_length v then false
  else begin
    for k = 0 to n - 1 do
      set_byte v (pos + k) (Int64.to_int (Int64.logand (Int64.shift_right_logical x (8 * k)) 0xFFL))
    done;
    true
  end


let float_unary = function
  | "caml_sqrt_float" -> Some sqrt | "caml_exp_float" -> Some exp | "caml_log_float" -> Some log
  | "caml_log10_float" -> Some log10 | "caml_log2_float" -> Some (fun x -> log x /. log 2.)
  | "caml_expm1_float" -> Some expm1 | "caml_log1p_float" -> Some log1p
  | "caml_sin_float" -> Some sin | "caml_cos_float" -> Some cos | "caml_tan_float" -> Some tan
  | "caml_asin_float" -> Some asin | "caml_acos_float" -> Some acos | "caml_atan_float" -> Some atan
  | "caml_sinh_float" -> Some sinh | "caml_cosh_float" -> Some cosh | "caml_tanh_float" -> Some tanh
  | "caml_ceil_float" -> Some ceil | "caml_floor_float" -> Some floor
  | "caml_trunc_float" -> Some (fun x -> if x < 0. then ceil x else floor x)
  | "caml_round_float" -> Some Float.round
  | "caml_cbrt_float" -> Some Float.cbrt | "caml_abs_float" -> Some abs_float
  | _ -> None

let float_binary = function
  | "caml_atan2_float" -> Some atan2 | "caml_power_float" -> Some ( ** ) | "caml_fmod_float" -> Some mod_float
  | "caml_hypot_float" -> Some hypot | "caml_copysign_float" -> Some copysign
  | _ -> None

(* Boxed integers: caml_int64_add, caml_int32_div, ...; computed in Int64, wrapped to 32 bits
   for Int32 and Nativeint. *)
type boxed_kind = I32 | I64 | Native

let boxed_op name =
  let try_prefix prefix kind =
    let n = String.length prefix in
    if String.length name > n && String.sub name 0 n = prefix then Some (kind, String.sub name n (String.length name - n))
    else None
  in
  match try_prefix "caml_int32_" I32 with
  | Some r -> Some r
  | None ->
    (match try_prefix "caml_int64_" I64 with Some r -> Some r | None -> try_prefix "caml_nativeint_" Native)

let boxed c ~kind op (arg : int -> int32) =
  let wrap x = match kind with I64 -> x | I32 | Native -> Int64.of_int32 (Int64.to_int32 x) in
  let value v = match kind with I64 -> int64_value v | I32 | Native -> Int64.of_int32 (field v 1) in
  let box x =
    match kind with
    | I64 -> int64 c x
    | I32 -> int32_box c ~id:custom_int32 (Int64.to_int32 x)
    | Native -> int32_box c ~id:custom_nativeint (Int64.to_int32 x)
  in
  let bits = if kind = I64 then 64 else 32 in
  let a () = value (arg 0) and b () = value (arg 1) in
  let shift f = Return (box (wrap (f (a ()) (int_of (arg 1) land (bits - 1))))) in
  let divide f =
    if Int64.equal (b ()) 0L then Raise (predefined c 5) else Return (box (wrap (f (a ()) (b ()))))
  in
  match op with
  | "add" -> Return (box (wrap (Int64.add (a ()) (b ()))))
  | "sub" -> Return (box (wrap (Int64.sub (a ()) (b ()))))
  | "mul" -> Return (box (wrap (Int64.mul (a ()) (b ()))))
  | "div" -> divide Int64.div
  | "mod" -> divide Int64.rem
  | "and" -> Return (box (Int64.logand (a ()) (b ())))
  | "or" -> Return (box (Int64.logor (a ()) (b ())))
  | "xor" -> Return (box (Int64.logxor (a ()) (b ())))
  | "neg" -> Return (box (wrap (Int64.neg (a ()))))
  | "shift_left" -> shift Int64.shift_left
  | "shift_right" -> shift Int64.shift_right
  | "shift_right_unsigned" ->
    let mask = if bits = 64 then -1L else 0xFFFF_FFFFL in
    shift (fun x n -> Int64.shift_right_logical (Int64.logand x mask) n)
  | "of_int" -> Return (box (wrap (Int64.of_int (int_of (arg 0)))))
  | "to_int" -> Return (val_int (Int64.to_int (a ())))
  | "of_float" -> Return (box (wrap (Int64.of_float (float_value (arg 0)))))
  | "to_float" -> Return (float c (Int64.to_float (a ())))
  | "compare" -> Return (val_int (compare (a ()) (b ())))
  | "of_int32" | "of_nativeint" -> Return (box (wrap (Int64.of_int32 (field (arg 0) 1))))
  | "to_int32" | "to_nativeint" ->
    Return (int32_box c ~id:(if op = "to_int32" then custom_int32 else custom_nativeint) (Int64.to_int32 (a ())))
  | "bits_of_float" ->
    (match kind with
     | I64 -> Return (box (Int64.bits_of_float (float_value (arg 0))))
     | I32 | Native -> Return (box (Int64.of_int32 (Int32.bits_of_float (float_value (arg 0))))))
  | "float_of_bits" ->
    (match kind with
     | I64 -> Return (float c (Int64.float_of_bits (a ())))
     | I32 | Native -> Return (float c (Int32.float_of_bits (Int64.to_int32 (a ())))))
  | "of_string" ->
    let str = string_value (arg 0) in
    (match
       match kind with
       | I64 -> Int64.of_string_opt str
       | I32 | Native -> Option.map Int64.of_int32 (Int32.of_string_opt str)
     with
     | Some x -> Return (box x)
     | None ->
       Raise (failure c ((match kind with I64 -> "Int64" | I32 -> "Int32" | Native -> "Nativeint") ^ ".of_string")))
  | _ -> raise (Unsupported ("caml_" ^ op))

let array_words a = if tag_of a = double_array_tag then 2 else 1

(* The message for an uncaught exception, as runtime/printexc.c's caml_format_exception: the
   constructor's name and its int or string arguments ("_" for anything else). *)
let format_exception ~globals exn =
  let c = { start = 0; heap = 0; limit = 0; globals } in
  let name constructor = string_value (field constructor 0) in
  if tag_of exn <> 0 then name exn
  else begin
    let constructor = field exn 0 in
    let special = List.exists (fun slot -> Int32.equal (predefined c slot) constructor) [ 7; 10; 11 ] in
    let bucket, start =
      let arg = field exn 1 in
      if size_of exn = 2 && special && is_block arg && tag_of arg = 0 then arg, 0 else exn, 1
    in
    let args =
      List.init (size_of bucket - start) (fun i ->
        let v = field bucket (start + i) in
        if not (is_block v) then string_of_int (int_of v)
        else if tag_of v = string_tag then "\"" ^ string_value v ^ "\""
        else "_")
    in
    name constructor ^ "(" ^ String.concat ", " args ^ ")"
  end

let run c name (args : int32 array) =
  let arg n = args.(n) in
  let iarg n = int_of (arg n) in
  match name with
  | "caml_register_named_value" ->
    let pair = alloc c ~tag:0 [ arg 0; arg 1 ] in
    let cell = alloc c ~tag:0 [ pair; peek 1 ] in
    poke 1 cell;
    Return unit
  | "caml_int64_float_of_bits" ->
    Return (alloc c ~tag:double_tag [ field (arg 0) 1; field (arg 0) 2 ])
  | "caml_ml_open_descriptor_in" | "caml_ml_open_descriptor_out" ->
    Return (channel c ~fd:(iarg 0))
  | "caml_ml_out_channels_list" ->
    let cons hd tl = alloc c ~tag:0 [ hd; tl ] in
    let stderr = channel c ~fd:2 in
    let stdout = channel c ~fd:1 in
    Return (cons stdout (cons stderr (val_int 0)))
  | "caml_ml_flush" -> Return unit
  | "caml_ml_output" | "caml_ml_output_bytes" ->
    let s = string_value (arg 1) in
    write_out (String.sub s (iarg 2) (iarg 3));
    Return unit
  | "caml_ml_output_char" ->
    write_out (String.make 1 (Char.chr (iarg 1 land 0xFF)));
    Return unit
  | "caml_sys_exit" -> Exit (iarg 0)
  | "caml_ml_string_length" | "caml_ml_bytes_length" -> Return (val_int (str_length (arg 0)))
  | "caml_create_bytes" -> Return (string c (String.make (iarg 0) '\000'))
  | "caml_string_of_bytes" | "caml_bytes_of_string" -> Return (string c (string_value (arg 0)))
  | "caml_blit_string" | "caml_blit_bytes" ->
    (* (src, src_pos, dst, dst_pos, len): through a copy of the source, as memmove *)
    let sp = iarg 1 and dp = iarg 3 and len = iarg 4 in
    if sp < 0 || dp < 0 || len < 0 || sp + len > str_length (arg 0) || dp + len > str_length (arg 2)
    then Raise (invalid_argument c "String.blit / Bytes.blit")
    else begin
      let tmp = Array.init len (fun k -> byte_at (arg 0) (sp + k)) in
      Array.iteri (fun k b -> set_byte (arg 2) (dp + k) b) tmp;
      Return unit
    end
  | "caml_string_get" | "caml_bytes_get" ->
    let i = iarg 1 in
    if i < 0 || i >= str_length (arg 0) then Raise (invalid_argument c "index out of bounds")
    else Return (val_int (byte_at (arg 0) i))
  | "caml_bytes_set" ->
    let i = iarg 1 in
    if i < 0 || i >= str_length (arg 0) then Raise (invalid_argument c "index out of bounds")
    else (set_byte (arg 0) i (iarg 2 land 0xFF); Return unit)
  | "caml_fill_bytes" ->
    (* (bytes, ofs, len, char) *)
    let ofs = iarg 1 and len = iarg 2 in
    if ofs < 0 || len < 0 || ofs + len > str_length (arg 0) then Raise (invalid_argument c "Bytes.fill")
    else (for k = ofs to ofs + len - 1 do set_byte (arg 0) k (iarg 3 land 0xFF) done; Return unit)
  | "caml_format_int" -> Return (string c (format_word (string_value (arg 0)) (Int32.of_int (iarg 1))))
  | "caml_format_float" -> Return (string c (format_float (string_value (arg 0)) (float_value (arg 1))))
  | "caml_float_of_string" ->
    (match float_of_string_opt (string_value (arg 0)) with
     | Some x -> Return (float c x)
     | None -> Raise (failure c "float_of_string"))
  | "caml_int_of_string" ->
    (* OCaml's own int_of_string already works in 31 bits here, as on a 32-bit ocamlrun. *)
    (match int_of_string_opt (string_value (arg 0)) with
     | Some n -> Return (val_int n)
     | None -> Raise (failure c "int_of_string"))
  | "caml_classify_float" ->
    Return (val_int (match classify_float (float_value (arg 0)) with
      | FP_normal -> 0 | FP_subnormal -> 1 | FP_zero -> 2 | FP_infinite -> 3 | FP_nan -> 4))
  | "caml_lt_float" -> Return (val_int (Bool.to_int (float_value (arg 0) < float_value (arg 1))))
  (* Sys: we are 32-bit, little-endian, Unix, bytecode. *)
  | "caml_sys_executable_name" -> Return (string c "ae350")
  | "caml_sys_proc_self_exe" -> Return none
  | "caml_sys_getenv_opt" -> Return none
  | "caml_sys_getenv" -> Raise (not_found c)
  | "caml_sys_get_config" ->
    let os_type = string c "Unix" in
    Return (alloc c ~tag:0 [ os_type; val_int 32; val_int 0 ])
  | "caml_sys_const_backend_type" -> Return (val_int 1)
  | "caml_sys_const_big_endian" -> Return (val_int 0)
  | "caml_sys_const_word_size" -> Return (val_int 32)
  | "caml_sys_const_int_size" -> Return (val_int 31)
  | "caml_sys_const_max_wosize" -> Return (val_int ((1 lsl 22) - 1))
  | "caml_sys_const_ostype_unix" -> Return (val_int 1)
  | "caml_sys_const_ostype_win32" | "caml_sys_const_ostype_cygwin" -> Return (val_int 0)
  | "caml_sys_io_buffer_size" -> Return (val_int 65536)
  | "caml_ml_set_binary_mode" | "caml_ml_set_channel_name" | "caml_ml_enable_runtime_warnings" ->
    Return unit
  | "caml_ml_runtime_warnings_enabled" -> Return (val_int 0)
  | "caml_ml_is_binary_mode" -> Return (val_int 1)
  | "caml_compare" | "caml_string_compare" | "caml_equal" | "caml_string_equal" | "caml_notequal"
  | "caml_string_notequal" | "caml_lessthan" | "caml_string_lessthan" | "caml_lessequal"
  | "caml_string_lessequal" | "caml_greaterthan" | "caml_string_greaterthan" | "caml_greaterequal"
  | "caml_string_greaterequal" ->
    let total = name = "caml_compare" || name = "caml_string_compare" in
    (match Compare.compare ~total (arg 0) (arg 1) with
     | exception Compare.Invalid msg -> Raise (invalid_argument c msg)
     | r ->
       let un = r = Compare.unordered in
       Return
         (match name with
          | "caml_compare" | "caml_string_compare" -> val_int (Compare.sign r)
          | "caml_equal" | "caml_string_equal" -> bool (r = 0)
          | "caml_notequal" | "caml_string_notequal" -> bool (r <> 0)
          | "caml_lessthan" | "caml_string_lessthan" -> bool (r < 0 && not un)
          | "caml_lessequal" | "caml_string_lessequal" -> bool (r <= 0 && not un)
          | "caml_greaterthan" | "caml_string_greaterthan" -> bool (r > 0)
          | _ -> bool (r >= 0)))
  | "caml_int_compare" -> Return (val_int (compare (iarg 0) (iarg 1)))
  (* Arrays (generic: float arrays are flat) *)
  | "caml_array_get" | "caml_array_unsafe_get" | "caml_array_get_addr" ->
    let a = arg 0 and i = iarg 1 in
    let flat = tag_of a = double_array_tag in
    let length = if flat then size_of a / 2 else size_of a in
    if (i < 0 || i >= length) && name <> "caml_array_unsafe_get"
    then Raise (invalid_argument c "index out of bounds")
    else if flat then Return (alloc c ~tag:double_tag [ field a (2 * i); field a ((2 * i) + 1) ])
    else Return (field a i)
  | "caml_array_set" | "caml_array_unsafe_set" | "caml_array_set_addr" ->
    let a = arg 0 and i = iarg 1 and v = arg 2 in
    let flat = tag_of a = double_array_tag in
    let length = if flat then size_of a / 2 else size_of a in
    if (i < 0 || i >= length) && name <> "caml_array_unsafe_set"
    then Raise (invalid_argument c "index out of bounds")
    else begin
      if flat then (set_field a (2 * i) (field v 0); set_field a ((2 * i) + 1) (field v 1))
      else set_field a i v;
      Return unit
    end
  | "caml_floatarray_get" | "caml_floatarray_unsafe_get" ->
    let a = arg 0 and i = iarg 1 in
    if (i < 0 || i >= size_of a / 2) && name = "caml_floatarray_get"
    then Raise (invalid_argument c "index out of bounds")
    else Return (alloc c ~tag:double_tag [ field a (2 * i); field a ((2 * i) + 1) ])
  | "caml_floatarray_set" | "caml_floatarray_unsafe_set" ->
    let a = arg 0 and i = iarg 1 and v = arg 2 in
    if (i < 0 || i >= size_of a / 2) && name = "caml_floatarray_set"
    then Raise (invalid_argument c "index out of bounds")
    else (set_field a (2 * i) (field v 0); set_field a ((2 * i) + 1) (field v 1); Return unit)
  (* Obj *)
  | "caml_obj_tag" ->
    let v = arg 0 in
    Return (val_int (if is_int v then 1000 else if not (is_block v) then 1001 else tag_of v))
  | "caml_obj_block" ->
    let t = iarg 0 and n = iarg 1 in
    if t = custom_tag || (t = string_tag && n = 0) || (t = closure_tag && n < 2)
    then Raise (invalid_argument c "Obj.new_block")
    else if n = 0 then Return (atom t)
    else begin
      let fields = List.init n (fun i ->
        if t = closure_tag && i = 1 then closinfo ~arity:0 ~delta:2
        else if t < no_scan_tag then unit else 0l) in
      Return (alloc c ~tag:t fields)
    end
  | "caml_obj_dup" ->
    let v = arg 0 in
    let n = size_of v in
    if n = 0 then Return v else Return (alloc c ~tag:(tag_of v) (List.init n (field v)))
  | "caml_obj_with_tag" ->
    let v = arg 1 in
    let n = size_of v in
    if n = 0 then Return (atom (iarg 0)) else Return (alloc c ~tag:(iarg 0) (List.init n (field v)))
  (* Single-domain atomics and domain-local storage *)
  | "caml_atomic_load_field" -> Return (field (arg 0) (iarg 1))
  | "caml_atomic_fetch_add_field" ->
    let old = field (arg 0) (iarg 1) in
    set_field (arg 0) (iarg 1) (val_int (int_of old + iarg 2));
    Return old
  | "caml_atomic_cas_field" ->
    if Int32.equal (field (arg 0) (iarg 1)) (arg 2)
    then (set_field (arg 0) (iarg 1) (arg 3); Return (bool true))
    else Return (bool false)
  | "caml_atomic_exchange_field" ->
    let old = field (arg 0) (iarg 1) in
    set_field (arg 0) (iarg 1) (arg 2);
    Return old
  | "caml_domain_dls_get" -> Return (peek 0)
  | "caml_domain_dls_set" -> poke 0 (arg 0); Return unit
  (* Bytes and strings as little-endian integers *)
  | "caml_string_get16" | "caml_bytes_get16" | "caml_string_get32" | "caml_bytes_get32"
  | "caml_string_get64" | "caml_bytes_get64" ->
    let n = if String.ends_with ~suffix:"16" name then 2 else if String.ends_with ~suffix:"32" name then 4 else 8 in
    (match bytes_get (arg 0) ~pos:(iarg 1) ~n with
     | None -> Raise (invalid_argument c "index out of bounds")
     | Some x ->
       (match n with
        | 2 -> Return (val_int (Int64.to_int x))
        | 4 -> Return (int32_box c ~id:custom_int32 (Int64.to_int32 x))
        | _ -> Return (int64 c x)))
  | "caml_bytes_set16" | "caml_bytes_set32" | "caml_bytes_set64" ->
    let n = if String.ends_with ~suffix:"16" name then 2 else if String.ends_with ~suffix:"32" name then 4 else 8 in
    let x =
      match n with
      | 2 -> Int64.of_int (iarg 2)
      | 4 -> Int64.of_int32 (field (arg 2) 1)
      | _ -> int64_value (arg 2)
    in
    if bytes_set (arg 0) ~pos:(iarg 1) ~n x then Return unit
    else Raise (invalid_argument c "index out of bounds")
  | "caml_bswap16" ->
    let x = iarg 0 in
    Return (val_int (((x land 0xFF) lsl 8) lor ((x lsr 8) land 0xFF)))
  | "caml_int32_bswap" | "caml_nativeint_bswap" ->
    let id = if name = "caml_int32_bswap" then custom_int32 else custom_nativeint in
    let x = field (arg 0) 1 in
    let byte n = Int32.logand (Int32.shift_right_logical x (8 * n)) 0xFFl in
    let swapped = List.fold_left (fun acc n -> Int32.logor (Int32.shift_left acc 8) (byte n)) 0l [ 0; 1; 2; 3 ] in
    Return (int32_box c ~id swapped)
  | "caml_int64_bswap" ->
    let x = int64_value (arg 0) in
    let byte n = Int64.logand (Int64.shift_right_logical x (8 * n)) 0xFFL in
    Return (int64 c (List.fold_left (fun acc n -> Int64.logor (Int64.shift_left acc 8) (byte n)) 0L [ 0; 1; 2; 3; 4; 5; 6; 7 ]))
  (* Boxed integers' formats *)
  | "caml_int32_format" | "caml_nativeint_format" ->
    Return (string c (format_word (string_value (arg 0)) (field (arg 1) 1)))
  | "caml_int64_format" ->
    let body, conv = strip_length (string_value (arg 0)) in
    let fmt = body ^ "L" ^ String.make 1 conv in
    Return (string c (Printf.sprintf (Scanf.format_from_string fmt "%Ld") (int64_value (arg 1))))
  (* Floats *)
  | "caml_add_float" -> Return (float c (float_value (arg 0) +. float_value (arg 1)))
  | "caml_sub_float" -> Return (float c (float_value (arg 0) -. float_value (arg 1)))
  | "caml_mul_float" -> Return (float c (float_value (arg 0) *. float_value (arg 1)))
  | "caml_div_float" -> Return (float c (float_value (arg 0) /. float_value (arg 1)))
  | "caml_neg_float" -> Return (float c (-. (float_value (arg 0))))
  | "caml_float_of_int" -> Return (float c (float_of_int (iarg 0)))
  | "caml_int_of_float" -> Return (val_int (int_of_float (float_value (arg 0))))
  | "caml_eq_float" -> Return (bool (float_value (arg 0) = float_value (arg 1)))
  | "caml_neq_float" -> Return (bool (float_value (arg 0) <> float_value (arg 1)))
  | "caml_le_float" -> Return (bool (float_value (arg 0) <= float_value (arg 1)))
  | "caml_gt_float" -> Return (bool (float_value (arg 0) > float_value (arg 1)))
  | "caml_ge_float" -> Return (bool (float_value (arg 0) >= float_value (arg 1)))
  | "caml_float_compare" -> Return (val_int (compare (float_value (arg 0)) (float_value (arg 1))))
  | "caml_frexp_float" ->
    let m, e = frexp (float_value (arg 0)) in
    let m = float c m in
    Return (alloc c ~tag:0 [ m; val_int e ])
  | "caml_modf_float" ->
    let f, i = modf (float_value (arg 0)) in
    let f = float c f in
    let i = float c i in
    Return (alloc c ~tag:0 [ f; i ])
  | "caml_ldexp_float" -> Return (float c (ldexp (float_value (arg 0)) (iarg 1)))
  | "caml_signbit_float" -> Return (bool (Int64.compare (Int64.bits_of_float (float_value (arg 0))) 0L < 0))
  | "caml_hexstring_of_float" -> Return (string c (Printf.sprintf "%h" (float_value (arg 0))))
  | _ when float_unary name <> None ->
    (match float_unary name with Some f -> Return (float c (f (float_value (arg 0)))) | None -> assert false)
  | _ when float_binary name <> None ->
    (match float_binary name with
     | Some f -> Return (float c (f (float_value (arg 0)) (float_value (arg 1))))
     | None -> assert false)
  (* Arrays *)
  | "caml_array_make" | "caml_make_vect" ->
    let n = iarg 0 and init = arg 1 in
    if n < 0 then Raise (invalid_argument c "Array.make")
    else if n = 0 then Return (atom 0)
    else if is_block init && tag_of init = double_tag then begin
      let lo = field init 0 and hi = field init 1 in
      Return (alloc c ~tag:double_array_tag (List.concat (List.init n (fun _ -> [ lo; hi ]))))
    end else Return (alloc c ~tag:0 (List.init n (fun _ -> init)))
  | "caml_array_blit" | "caml_floatarray_blit" | "caml_uniform_array_blit" ->
    (* (src, src_pos, dst, dst_pos, len), overlapping like memmove *)
    let src = arg 0 and dst = arg 2 in
    let words = array_words src in
    let from = words * iarg 1 and to_ = words * iarg 3 and n = words * iarg 4 in
    let values = Array.init n (fun k -> field src (from + k)) in
    Array.iteri (fun k v -> set_field dst (to_ + k) v) values;
    Return unit
  | "caml_array_fill" | "caml_floatarray_fill" | "caml_uniform_array_fill" ->
    let a = arg 0 and v = arg 3 in
    if tag_of a = double_array_tag then
      for k = iarg 1 to iarg 1 + iarg 2 - 1 do
        set_field a (2 * k) (field v 0);
        set_field a ((2 * k) + 1) (field v 1)
      done
    else for k = iarg 1 to iarg 1 + iarg 2 - 1 do set_field a k v done;
    Return unit
  | "caml_array_sub" | "caml_floatarray_sub" | "caml_uniform_array_sub" ->
    let a = arg 0 in
    let words = array_words a in
    let n = words * iarg 2 in
    if n = 0 then Return (atom 0)
    else Return (alloc c ~tag:(tag_of a) (List.init n (fun k -> field a ((words * iarg 1) + k))))
  | "caml_array_append" | "caml_floatarray_append" | "caml_uniform_array_append" ->
    let a = arg 0 and b = arg 1 in
    let all = List.init (size_of a) (field a) @ List.init (size_of b) (field b) in
    let t = if size_of a > 0 then tag_of a else tag_of b in
    if all = [] then Return (atom 0) else Return (alloc c ~tag:t all)
  | "caml_array_concat" | "caml_floatarray_concat" | "caml_uniform_array_concat" ->
    let rec arrays l = if is_int l then [] else field l 0 :: arrays (field l 1) in
    let arrays = arrays (arg 0) in
    let all = List.concat_map (fun a -> List.init (size_of a) (field a)) arrays in
    (match List.find_opt (fun a -> size_of a > 0) arrays with
     | None -> Return (atom 0)
     | Some a -> Return (alloc c ~tag:(tag_of a) all))
  | "caml_floatarray_create" | "caml_array_create_float" ->
    let n = iarg 0 in
    Return (if n = 0 then atom 0 else alloc c ~tag:double_array_tag (List.init (2 * n) (fun _ -> 0l)))
  (* Lazy *)
  | "caml_array_of_uniform_array" ->
    (* Flatten an array of boxed floats; anything else is already right. *)
    let a = arg 0 in
    let n = size_of a in
    if n > 0 && is_block (field a 0) && tag_of (field a 0) = double_tag
    then Return (alloc c ~tag:double_array_tag (List.concat_map (fun v -> [ field v 0; field v 1 ]) (List.init n (field a))))
    else Return a
  | "caml_lazy_make_forward" -> Return (alloc c ~tag:250 [ arg 0 ])
  | "caml_lazy_update_to_forcing" ->
    let v = arg 0 in
    if is_block v && tag_of v = 246 then (poke (word_of v - 1) (header ~size:(size_of v) ~tag:244); Return (val_int 0))
    else Return (val_int 1)
  | "caml_lazy_reset_to_lazy" -> poke (word_of (arg 0) - 1) (header ~size:(size_of (arg 0)) ~tag:246); Return unit
  | "caml_lazy_update_to_forward" -> poke (word_of (arg 0) - 1) (header ~size:(size_of (arg 0)) ~tag:250); Return unit
  | "caml_atomic_make_contended" -> Return (alloc c ~tag:0 [ arg 0 ])
  | "caml_ml_mutex_new" -> Return (alloc c ~tag:custom_tag [ val_int (Char.code 'm'); val_int 0 ])
  | "caml_ml_mutex_lock" | "caml_ml_mutex_unlock" -> Return unit
  | "caml_ml_mutex_try_lock" -> Return (bool true)
  | "caml_get_exception_raw_backtrace" -> Return (atom 0)
  | "caml_restore_raw_backtrace" | "caml_install_signal_handler" -> Return unit
  | "caml_sys_convert_signal_number" | "caml_sys_rev_convert_signal_number" -> Return (arg 0)
  | _ when boxed_op name <> None ->
    (match boxed_op name with Some (kind, op) -> boxed c ~kind op arg | None -> assert false)
  | name -> raise (Unsupported name)
