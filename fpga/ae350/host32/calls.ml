(* Host calls for a program on the machine, as in host/host_calls.ml, with the
   machine's words as int32: the same functions, ported. Memory is the machine's
   data memory, by word address, through the link. *)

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
type call = { start : int; mutable heap : int; limit : int }

exception Need of int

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

let channel c ~fd = alloc c ~tag:custom_tag [ custom_channel; val_int fd; val_int 1 ]
let channel_fd chan = int_of (field chan 1)

let write_out s =
  String.iter (fun ch -> if ch = '\n' then uart_put 13; uart_put (Char.code ch)) s

type result =
  | Return of int32
  | Exit of int

exception Unsupported of string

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
  | name -> raise (Unsupported name)
