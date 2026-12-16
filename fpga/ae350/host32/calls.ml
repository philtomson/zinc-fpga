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

(* A block of [size] fields whose contents the caller writes before the core runs again. *)
let alloc_block c ~tag ~size =
  if c.heap + 1 + size > c.limit then raise (Need (c.heap + 1 + size - c.start));
  let block = c.heap in
  poke block (header ~size ~tag);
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
  let b = Bytes.make (4 * wosize) '\000' in
  Bytes.blit_string s 0 b 0 len;
  Bytes.set b ((4 * wosize) - 1) (Char.chr ((wosize * 4) - 1 - len));
  let v = alloc_block c ~tag:string_tag ~size:wosize in
  let w = word_of v in
  for k = 0 to wosize - 1 do poke (w + k) (Bytes.get_int32_le b (4 * k)) done;
  v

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

(* Words of constant blocks (the parser's and lexer's tables), kept from one host call to the
   next: a lexer is called once a token and reads the same entries again and again, and each
   read that misses is a round trip to the board. The tables never change, but a collection
   moves blocks and reuses their addresses, so [sync] empties the cache when the core's
   collection count changes. A block is kept in lines of 64 words, each filled from that block
   alone, as the words around a table may change. *)
module Const = struct
  type block = { size : int; lines : int32 array array }
  let line_words = 64
  let blocks : (int, block) Hashtbl.t = Hashtbl.create 64
  let collections = ref (-1)
  let last_first = ref (-1)
  let last_block = ref { size = 0; lines = [||] }
  let reset () = Hashtbl.reset blocks; collections := -1; last_first := -1
  let sync n = if n <> !collections then begin Hashtbl.reset blocks; collections := n; last_first := -1 end
  let block first =
    if first = !last_first then !last_block
    else begin
      let b =
        match Hashtbl.find_opt blocks first with
        | Some b -> b
        | None ->
          let size = Int32.to_int (Int32.shift_right_logical (peek (first - 1)) 10) in
          let b = { size; lines = Array.make ((size + line_words - 1) / line_words) [||] } in
          Hashtbl.add blocks first b; b
      in
      last_first := first; last_block := b; b
    end
  (* Word [i] of the block [v]. *)
  let word v i =
    let first = word_of v in
    let b = block first in
    if i < 0 || i >= b.size then peek (first + i)
    else begin
      let l = i / line_words in
      let line =
        if Array.length b.lines.(l) > 0 then b.lines.(l)
        else begin
          let lo = l * line_words in
          let hi = min b.size (lo + line_words) in
          let a = Array.make (hi - lo) 0l in
          for k = lo to hi - 1 do a.(k - lo) <- peek (first + k) done;
          b.lines.(l) <- a; a
        end
      in
      line.(i - (l * line_words))
    end
  let field = word
  let byte v i =
    Int32.to_int (Int32.logand (Int32.shift_right_logical (word v (i / 4)) (8 * (i mod 4))) 0xFFl)
end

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
  | Set_globals of int32  (* caml_realloc_global: point the core at this block, then return () *)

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



(* 1-D bigarrays: [custom_bigarray; kind; layout; length; data words...]; a view is
   [custom_bigarray_view; kind; layout; length; parent; byte offset]. Kinds as in Bigarray:
   0 float32, 1 float64, 2 sint8, 3 uint8, 4 sint16, 5 uint16, 6 int32, 7 int64, 8 caml_int,
   9 nativeint, 12 char. *)
module Bigarray = struct
  let custom_bigarray = val_int (Char.code 'b')
  let custom_bigarray_view = val_int (Char.code 'v')
  let element_bytes = function
    | 0 | 6 | 8 | 9 -> 4
    | 1 | 7 -> 8
    | 2 | 3 | 12 -> 1
    | 4 | 5 -> 2
    | kind -> raise (Unsupported (Printf.sprintf "bigarray kind %d" kind))
  let kind ba = int_of (field ba 1)
  let layout ba = int_of (field ba 2)
  let length ba = int_of (field ba 3)
  let data_word = 4

  let rec resolve ba ~ofs =
    if Int32.equal (field ba 0) custom_bigarray_view
    then resolve (field ba 4) ~ofs:(ofs + int_of (field ba 5))
    else ba, ofs

  let read ba ~ofs ~n =
    let ba, ofs = resolve ba ~ofs in
    let x = ref 0L in
    for k = 0 to n - 1 do
      let byte_ofs = ofs + k in
      let w = field ba (data_word + (byte_ofs / 4)) in
      let byte = Int32.to_int (Int32.logand (Int32.shift_right_logical w (8 * (byte_ofs mod 4))) 0xFFl) in
      x := Int64.logor !x (Int64.shift_left (Int64.of_int byte) (8 * k))
    done;
    !x

  let write ba ~ofs ~n x =
    let ba, ofs = resolve ba ~ofs in
    for k = 0 to n - 1 do
      let byte_ofs = ofs + k in
      let i = data_word + (byte_ofs / 4) in
      let shift = 8 * (byte_ofs mod 4) in
      let byte = Int32.of_int (Int64.to_int (Int64.logand (Int64.shift_right_logical x (8 * k)) 0xFFL)) in
      let w = field ba i in
      set_field ba i (Int32.logor (Int32.logand w (Int32.lognot (Int32.shift_left 0xFFl shift))) (Int32.shift_left byte shift))
    done

  let create c ~kind ~layout ~length =
    let words = ((length * element_bytes kind) + 3) / 4 in
    alloc c ~tag:custom_tag ([ custom_bigarray; val_int kind; val_int layout; val_int length ] @ List.init words (fun _ -> 0l))

  let get c ba i =
    let k = kind ba in
    let n = element_bytes k in
    let x = read ba ~ofs:(i * n) ~n in
    let sign bits = let unused = 64 - bits in Int64.shift_right (Int64.shift_left x unused) unused in
    match k with
    | 0 -> float c (Int32.float_of_bits (Int64.to_int32 x))
    | 1 -> float c (Int64.float_of_bits x)
    | 2 -> val_int (Int64.to_int (sign 8))
    | 4 -> val_int (Int64.to_int (sign 16))
    | 3 | 5 | 12 -> val_int (Int64.to_int x)
    | 6 -> int32_box c ~id:custom_int32 (Int64.to_int32 x)
    | 7 -> int64 c x
    | 8 -> val_int (Int64.to_int x)
    | 9 -> int32_box c ~id:custom_nativeint (Int64.to_int32 x)
    | _ -> raise (Unsupported "bigarray kind")

  let set ba i v =
    let k = kind ba in
    let n = element_bytes k in
    let x =
      match k with
      | 0 -> Int64.of_int32 (Int32.bits_of_float (float_value v))
      | 1 -> Int64.bits_of_float (float_value v)
      | 2 | 3 | 4 | 5 | 12 | 8 -> Int64.of_int (int_of v)
      | 6 | 9 -> Int64.of_int32 (field v 1)
      | 7 -> int64_value v
      | _ -> raise (Unsupported "bigarray kind")
    in
    write ba ~ofs:(i * n) ~n x

  (* Fortran layout (1) indexes from 1. *)
  let index ba i = if layout ba = 1 then i - 1 else i
end


(* The parser and lexer automata of runtime/parsing.c and runtime/lexing.c (host/engines.ml). *)
module Engines = struct
  exception Failure_lexing_empty_token

  (* Byte [i] of a string block, and 16-bit table entries (little-endian). *)
  let ushort s i = Const.byte s (2 * i) lor (Const.byte s ((2 * i) + 1) lsl 8)
  let short s i = let v = ushort s i in if v >= 0x8000 then v - 0x10000 else v

  let errcode = 256

  let parse_engine ~tables ~env ~cmd ~arg =
    let t n = Const.field tables n in
    let short_t n i = short (t n) i in
    let e n = field env n in
    let set_e n x = set_field env n x in
    let ie n = int_of (e n) in
    let tablesize = int_of (t 10) in
    let state = ref 0 and sp = ref 0 and errflag = ref 0 and n = ref 0 and n2 = ref 0 in
    let save () = set_e 13 (val_int !sp); set_e 14 (val_int !state); set_e 15 (val_int !errflag) in
    let restore () = sp := ie 13; state := ie 14; errflag := ie 15 in
    let curr_char () = ie 6 in
    let in_table n1 x ~expect =
      n2 := n1 + x;
      n1 <> 0 && !n2 >= 0 && !n2 <= tablesize && short_t 12 !n2 = expect
    in
    (* Tables: transl_const 1, transl_block 2, lhs 3, len 4, defred 5, dgoto 6, sindex 7,
       rindex 8, gindex 9, tablesize 10, table 11, check 12. Env: s_stack 0, v_stack 1,
       symb_start_stack 2, symb_end_stack 3, stacksize 4, stackbase 5, curr_char 6, lval 7,
       symb_start 8, symb_end 9, asp 10, rule_len 11, rule_number 12, sp 13, state 14,
       errflag 15. Output codes: read_token 0, raise_parse_error 1, grow_stacks_1 2,
       grow_stacks_2 3, compute_semantic_action 4, call_error_function 5. *)
    let rec loop () =
      n := short_t 5 !state;
      if !n <> 0 then reduce ()
      else if curr_char () >= 0 then testshift ()
      else (save (); 0)
    and testshift () =
      let c = curr_char () in
      if in_table (short_t 7 !state) c ~expect:c then shift ()
      else if in_table (short_t 8 !state) c ~expect:c then (n := short_t 11 !n2; reduce ())
      else if !errflag > 0 then recover ()
      else (save (); 5)
    and recover () =
      if !errflag < 3 then begin
        errflag := 3;
        let rec discard () =
          let state1 = int_of (field (e 0) !sp) in
          if in_table (short_t 7 state1) errcode ~expect:errcode then shift_recover ()
          else if !sp <= ie 5 then 1
          else (decr sp; discard ())
        in
        discard ()
      end
      else if curr_char () = 0 then 1
      else (set_e 6 (val_int (-1)); loop ())
    and shift () =
      set_e 6 (val_int (-1));
      if !errflag > 0 then decr errflag;
      shift_recover ()
    and shift_recover () =
      state := short_t 11 !n2;
      incr sp;
      if !sp < ie 4 then push () else (save (); 2)
    and push () =
      set_field (e 0) !sp (val_int !state);
      set_field (e 1) !sp (e 7);
      set_field (e 2) !sp (e 8);
      set_field (e 3) !sp (e 9);
      loop ()
    and reduce () =
      let len = short_t 4 !n in
      set_e 10 (val_int !sp);
      set_e 12 (val_int !n);
      set_e 11 (val_int len);
      sp := !sp - len + 1;
      let lhs = short_t 3 !n in
      let state1 = int_of (field (e 0) (!sp - 1)) in
      if in_table (short_t 9 lhs) state1 ~expect:state1 then state := short_t 11 !n2
      else state := short_t 6 lhs;
      if !sp < ie 4 then semantic_action () else (save (); 3)
    and semantic_action () = save (); 4
    in
    let result =
      match cmd with
      | 0 -> state := 0; sp := ie 13; errflag := 0; loop ()
      | 1 ->
        restore ();
        if is_int arg then begin
          set_e 6 (field (t 1) (int_of arg));
          set_e 7 (val_int 0)
        end else begin
          let tag = tag_of arg in
          set_e 6 (field (t 2) tag);
          set_e 7 (field arg 0)
        end;
        testshift ()
      | 2 -> restore (); push ()
      | 3 -> restore (); semantic_action ()
      | 4 ->
        restore ();
        set_field (e 0) !sp (val_int !state);
        set_field (e 1) !sp arg;
        let asp = ie 10 in
        let end_ = field (e 3) asp in
        set_field (e 3) !sp end_;
        if !sp > asp then set_field (e 2) !sp end_;
        loop ()
      | 5 -> restore (); recover ()
      | c -> failwith (Printf.sprintf "caml_parse_engine: bad command %d" c)
    in
    val_int result

  (* The lexer, with ([new_]) or without memory of positions. *)
  let lex_engine ~new_ ~tbl ~start_state ~lexbuf =
    let t n = Const.field tbl n in
    let l n = int_of (field lexbuf n) in
    let set_l n x = set_field lexbuf n (val_int x) in
    let mem () = field lexbuf 9 in
    (* Lexbuf: lex_buffer 1, lex_buffer_len 2, lex_start_pos 4, lex_curr_pos 5, lex_last_pos 6,
       lex_last_action 7, lex_eof_reached 8, lex_mem 9. Lextab: base 0, backtrk 1, default 2,
       trans 3, check 4, base_code 5, backtrk_code 6, default_code 7, trans_code 8,
       check_code 9, code 10. *)
    let run ~curr_pos pc =
      let code = t 10 in
      let rec go pc =
        let dst = Const.byte code pc in
        if dst <> 0xff then begin
          let src = Const.byte code (pc + 1) in
          let v =
            if src = 0xff then (match curr_pos with Some p -> val_int p | None -> val_int (-1))
            else field (mem ()) src
          in
          set_field (mem ()) dst v;
          go (pc + 2)
        end
      in
      go pc
    in
    let state = ref start_state in
    if !state >= 0 then begin
      let curr = l 5 in
      set_l 6 curr; set_l 4 curr; set_l 7 (-1)
    end else state := - !state - 1;
    let rec step () =
      let base = short (t 0) !state in
      if base < 0 then begin
        if new_ then run ~curr_pos:None (ushort (t 5) !state);
        -base - 1
      end else begin
        let backtrk = short (t 1) !state in
        if backtrk >= 0 then begin
          if new_ then run ~curr_pos:None (ushort (t 6) !state);
          set_l 6 (l 5);
          set_l 7 backtrk
        end;
        let curr = l 5 in
        if curr >= l 2 && Int32.equal (field lexbuf 8) (val_int 0) then - !state - 1
        else begin
          let c =
            if curr >= l 2 then 256
            else begin
              let ch = byte_at (field lexbuf 1) curr in
              set_l 5 (curr + 1);
              ch
            end
          in
          let pstate = !state in
          if short (t 4) (base + c) = !state then state := short (t 3) (base + c)
          else state := short (t 2) !state;
          if !state < 0 then begin
            set_l 5 (l 6);
            let action = l 7 in
            if action = -1 then raise Failure_lexing_empty_token else action
          end else begin
            if new_ then begin
              let base_code = ushort (t 5) pstate in
              let pc_off =
                if short (t 9) (base_code + c) = pstate then ushort (t 8) (base_code + c)
                else ushort (t 7) pstate
              in
              if pc_off > 0 then run ~curr_pos:(Some (l 5)) pc_off
            end;
            if c = 256 then set_field lexbuf 8 (val_int 0);
            step ()
          end
        end
      end
    in
    val_int (step ())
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

(* Named values (caml_register_named_value): a list of (name, value) pairs in word 1. *)
let named_value name =
  let rec find l =
    if is_int l then None
    else begin
      let pair = field l 0 in
      if String.equal (string_value (field pair 0)) name then Some (field pair 1)
      else find (field l 1)
    end in
  find (peek 1)

let named_exception name =
  match named_value name with
  | Some v -> v
  | None -> failwith ("named value " ^ name ^ " isn't registered")

(* Fibers (isa/layout.ml, the DDR layout): a stack's record, its handle, and taking a
   continuation's stack. *)
let fiber_slots = 64
let fiber_words = 4096
let stack_words = (256 * 1024) + (64 * 4096)
let record_words = 8
let stack_top = (1 lsl 24) - record_words
let fiber_base = stack_top - stack_words
let fiber_record k = fiber_base + ((k + 1) * fiber_words) - record_words
let null_stack = 1l
let record_handle_value = 0 and record_handle_exn = 1 and record_handle_effect = 2
let record_parent = 3 and record_sp = 4 and record_live = 5

let unhandled_effect c eff = alloc c ~tag:0 [ named_exception "Effect.Unhandled"; eff ]

let continuation_use cont =
  let v = field cont 0 in
  set_field cont 0 null_stack;
  v

(* The effect instructions the core hands to the host: PERFORM with no handler,
   RESUME of a used continuation, REPERFORMTERM of an unhandled effect. *)
let effect_op c name ~accu ~sp =
  match name with
  | "@PERFORM" -> Raise (unhandled_effect c accu)
  | "@RESUME" | "@RESUMETERM" -> Raise (named_exception "Effect.Continuation_already_resumed")
  | "@REPERFORMTERM" ->
    let exn = unhandled_effect c accu in
    let cont = peek sp in
    let stack = continuation_use cont in
    if Int32.equal stack null_stack
    then Raise (named_exception "Effect.Continuation_already_resumed")
    else (poke sp exn; Return stack)
  | _ -> raise (Unsupported name)

let alloc_stack c (arg : int -> int32) =
  let rec free k =
    if k >= fiber_slots then None
    else if Int32.equal (peek (fiber_record k + record_live)) 0l then Some (fiber_record k)
    else free (k + 1) in
  match free 0 with
  | None -> Raise (predefined c 0)   (* Out_of_memory *)
  | Some r ->
    poke (r + record_handle_value) (arg 0);
    poke (r + record_handle_exn) (arg 1);
    poke (r + record_handle_effect) (arg 2);
    poke (r + record_parent) null_stack;
    (* An empty stack holds just the trap offset that RESUME restores. *)
    poke (r - 1) (val_int 1);
    poke (r + record_sp) (Int32.of_int (r - 1));
    poke (r + record_live) 1l;
    Return (Int32.add (pointer ~word:r) 1l)

(* ---- Files: the read-only bundle (the Link_io fs functions), and a writable in-memory file system over
   it. RAM files are named by the path given, live in the heap and last until the program
   exits; their descriptors start at ram_base. ---- *)
type ramfile = { mutable data : Bytes.t; mutable len : int }
type handle = { file : ramfile; mutable pos : int }
let ram : (string, ramfile) Hashtbl.t = Hashtbl.create 8
let handles : (int, handle) Hashtbl.t = Hashtbl.create 8
let ram_base = 1 lsl 20
let next_ram_fd = ref ram_base

let ram_write h s =
  let n = String.length s in
  let f = h.file in
  if h.pos + n > Bytes.length f.data then begin
    let bigger = Bytes.make (max (h.pos + n) (2 * Bytes.length f.data + 64)) '\000' in
    Bytes.blit f.data 0 bigger 0 f.len;
    f.data <- bigger
  end;
  if h.pos > f.len then Bytes.fill f.data f.len (h.pos - f.len) '\000';
  Bytes.blit_string s 0 f.data h.pos n;
  h.pos <- h.pos + n;
  if h.pos > f.len then f.len <- h.pos

let f_read fd len =
  if fd < ram_base then fs_read fd len
  else begin
    let h = Hashtbl.find handles fd in
    let n = max 0 (min len (h.file.len - h.pos)) in
    let s = Bytes.sub_string h.file.data h.pos n in
    h.pos <- h.pos + n;
    s
  end
let f_seek fd p = if fd < ram_base then fs_seek fd p else (Hashtbl.find handles fd).pos <- p
let f_size fd = if fd < ram_base then fs_size fd else (Hashtbl.find handles fd).file.len
let f_close fd = if fd < ram_base then fs_close fd else Hashtbl.remove handles fd
let f_exists p = Hashtbl.mem ram p || fs_exists p
let f_is_dir p = fs_is_dir p
let f_read_dir p =
  let d = if p <> "" && p.[String.length p - 1] = '/' then p else p ^ "/" in
  let ld = String.length d in
  let mine = Hashtbl.fold (fun name _ acc ->
    if String.length name > ld && String.sub name 0 ld = d && not (String.contains_from name ld '/')
    then String.sub name ld (String.length name - ld) :: acc else acc) ram [] in
  List.sort_uniq compare (fs_read_dir p @ mine)

(* open: flags are the Open_* constructors' numbers. Raises Not_found-like errors as strings. *)
let f_open path flags =
  let has n = List.mem n flags in
  let writing = has 1 || has 2 || has 3 || has 4 in
  let handle f ~append =
    let fd = !next_ram_fd in
    incr next_ram_fd;
    Hashtbl.replace handles fd { file = f; pos = (if append then f.len else 0) };
    Ok fd in
  match Hashtbl.find_opt ram path with
  | Some f ->
    if has 3 && has 5 then Error (path ^ ": File exists")
    else begin
      if has 4 then f.len <- 0;
      handle f ~append:(has 2)
    end
  | None ->
    if writing then begin
      if fs_exists path then Error (path ^ ": Read-only file system")
      else if has 3 then begin
        let f = { data = Bytes.create 0; len = 0 } in
        Hashtbl.replace ram path f;
        handle f ~append:false
      end else Error (path ^ ": No such file or directory")
    end else begin
      let fd = fs_open path in
      if fd < 0 then Error (path ^ ": No such file or directory") else Ok fd
    end

(* Input channels: a buffer per descriptor. Descriptor 0 is the console, read a line at a time
   (echoed, with backspace; Ctrl-D ends the input); files come from Link_io's file system. *)
type input = { mutable buf : string; mutable pos : int; mutable offset : int; mutable eof : bool }
let inputs : (int, input) Hashtbl.t = Hashtbl.create 8
let input_state fd =
  match Hashtbl.find_opt inputs fd with
  | Some st -> st
  | None -> let st = { buf = ""; pos = 0; offset = 0; eof = false } in Hashtbl.replace inputs fd st; st
let available st = String.length st.buf - st.pos

let console_line st =
  let line = Buffer.create 80 in
  let rec go () =
    match uart_get () with
    | 4 -> st.eof <- true
    | 13 | 10 -> uart_put 13; uart_put 10; Buffer.add_char line '\n'
    | 8 | 127 ->
      if Buffer.length line > 0 then begin
        Buffer.truncate line (Buffer.length line - 1);
        uart_put 8; uart_put 32; uart_put 8
      end;
      go ()
    | b -> uart_put b; Buffer.add_char line (Char.chr b); go ()
  in
  go ();
  Buffer.contents line

(* Read more into the buffer: how many bytes arrived (0 at the end). *)
let fill fd st =
  if st.eof then 0
  else begin
    let more = if fd = 0 then console_line st else f_read fd 65536 in
    if fd <> 0 && more = "" then st.eof <- true;
    st.buf <- String.sub st.buf st.pos (available st) ^ more;
    st.pos <- 0;
    st.offset <- st.offset + String.length more;
    String.length more
  end

let rec ensure fd st n = if available st < n && fill fd st > 0 then ensure fd st n

let chan_fd v = int_of (field v 1)
let bad_descriptor c = Raise (sys_error c "Bad file descriptor")

(* Weak arrays and ephemerons: [link; data; key 0; key 1; ...], an empty slot holds [ephe_none]. *)
let ephe_none = atom 251
let ephe_first_key = 2
let ephe_get c e i =
  let v = field e i in
  if Int32.equal v ephe_none then none else alloc c ~tag:0 [ v ]

(* Method lookup by binary search in an object's method table (caml_get_public_method). *)
let public_method obj tag =
  let meths = field obj 0 in
  let li = ref 3 and hi = ref (Int32.to_int (field meths 0)) in
  while !li < !hi do
    let mi = ((!li + !hi) lsr 1) lor 1 in
    if Int32.compare tag (field meths mi) < 0 then hi := mi - 2 else li := mi
  done;
  field meths (!li - 1)

(* ---- The toplevel's view of itself ---- *)

(* The program's own tables, set by the runner: the SYMB and CRCS sections (marshalled), the
   primitive names, and how many code words the image has. *)
type exe = { symb : string; crcs : string; prims : string array; code_words : int }
let exe = ref { symb = ""; crcs = ""; prims = [||]; code_words = 0 }
let code_top = ref (-1)
let new_sites : (int * int * string) list ref = ref []   (* C call sites of code just compiled *)
let pending_code : (int * int32 array) list ref = ref []
let flush_code () =
  List.iter (fun (base, words) -> bulk_code base words) (List.rev !pending_code);
  pending_code := []

(* A new program: forget the last one's compiled code, open files and unmarshalling ids. *)
let reset () =
  code_top := -1;
  new_sites := [];
  pending_code := [];
  Hashtbl.reset inputs;
  Const.reset ()

exception Intern_error of string

(* Unmarshalling (runtime/intern.c) into the heap: input_value, for .cmi files and the
   program's symbol tables. The data may come from a 64-bit runtime; integers that don't fit
   in 31 bits are an error, as on a real 32-bit runtime. *)
let next_oid = ref (1 lsl 28)

let intern_header s ~pos =
  if String.length s - pos < 20 then raise (Intern_error "input_value: truncated object");
  let magic = String.get_int32_be s pos in
  if Int32.equal magic 0x8495A6BEl then
    (20, Int32.to_int (String.get_int32_be s (pos + 4)), Int32.to_int (String.get_int32_be s (pos + 8)))
  else if Int32.equal magic 0x8495A6BFl then begin
    if String.length s - pos < 32 then raise (Intern_error "input_value: truncated object");
    (32, Int64.to_int (String.get_int64_be s (pos + 8)), Int64.to_int (String.get_int64_be s (pos + 16)))
  end
  else if Int32.equal magic 0x8495A6BDl then raise (Intern_error "input_value: compressed object, cannot decompress")
  else raise (Intern_error "input_value: bad object")

let intern_value c s ~pos ~num_objects =
  let table = Array.make (max num_objects 1) 0l in
  let count = ref 0 in
  let p = ref pos in
  let byte () = let b = Char.code s.[!p] in incr p; b in
  let u2 () = let a = byte () in let b = byte () in (a lsl 8) lor b in
  let u4 () = let v = String.get_int32_be s !p in p := !p + 4; v in
  let u8 () = let v = String.get_int64_be s !p in p := !p + 8; v in
  let remember v = table.(!count) <- v; incr count; v in
  let too_big () = raise (Intern_error "input_value: integer too large") in
  let int32_val n =
    if Int32.compare n (-0x40000000l) < 0 || Int32.compare n 0x3FFFFFFFl > 0 then too_big () else val_int (Int32.to_int n) in
  let int64_val n =
    if Int64.compare n (-0x40000000L) < 0 || Int64.compare n 0x3FFFFFFFL > 0 then too_big () else val_int (Int64.to_int n) in
  let str len = let v = string c (String.sub s !p len) in p := !p + len; remember v in
  let double_words ~little =
    let b = Array.init 8 (fun _ -> byte ()) in
    let b = if little then b else Array.init 8 (fun k -> b.(7 - k)) in
    let word k =
      Int32.(logor (of_int b.(k)) (logor (shift_left (of_int b.(k + 1)) 8)
        (logor (shift_left (of_int b.(k + 2)) 16) (shift_left (of_int b.(k + 3)) 24)))) in
    word 0, word 4 in
  let double ~little =
    let lo, hi = double_words ~little in
    remember (alloc c ~tag:double_tag [ lo; hi ]) in
  let double_array n ~little =
    if n = 0 then atom 0
    else begin
      let words = List.concat (List.init n (fun _ -> let lo, hi = double_words ~little in [ lo; hi ])) in
      remember (alloc c ~tag:254 words)
    end in
  let custom ~with_len =
    let start = !p in
    while s.[!p] <> '\000' do incr p done;
    let name = String.sub s start (!p - start) in
    incr p;
    if with_len then p := !p + 12;
    match name with
    | "_j" ->
      let x = u8 () in
      remember (alloc c ~tag:custom_tag [ custom_int64; Int64.to_int32 x; Int64.to_int32 (Int64.shift_right_logical x 32) ])
    | "_i" -> remember (alloc c ~tag:custom_tag [ custom_int32; u4 () ])
    | "_n" ->
      (match byte () with
       | 1 -> remember (alloc c ~tag:custom_tag [ custom_nativeint; u4 () ])
       | _ -> raise (Intern_error "input_value: nativeint too large"))
    | name -> raise (Intern_error ("input_value: unknown custom block " ^ name)) in
  let rec read () =
    let code = byte () in
    if code >= 0x80 then block (code land 0xF) ((code lsr 4) land 0x7)
    else if code >= 0x40 then val_int (code land 0x3F)
    else if code >= 0x20 then str (code land 0x1F)
    else
      match code with
      | 0x00 -> let b = byte () in val_int (if b >= 128 then b - 256 else b)
      | 0x01 -> let v = u2 () in val_int (if v >= 32768 then v - 65536 else v)
      | 0x02 -> int32_val (u4 ())
      | 0x03 -> int64_val (u8 ())
      | 0x04 -> table.(!count - byte ())
      | 0x05 -> table.(!count - u2 ())
      | 0x06 -> table.(!count - Int32.to_int (u4 ()))
      | 0x14 -> table.(!count - Int64.to_int (u8 ()))
      | 0x08 ->
        let h = u4 () in
        block (Int32.to_int (Int32.logand h 0xFFl)) (Int32.to_int (Int32.shift_right_logical h 10))
      | 0x13 ->
        let h = u8 () in
        block (Int64.to_int (Int64.logand h 0xFFL)) (Int64.to_int (Int64.shift_right_logical h 10))
      | 0x09 -> str (byte ())
      | 0x0A -> str (Int32.to_int (u4 ()))
      | 0x15 -> str (Int64.to_int (u8 ()))
      | 0x0B -> double ~little:false
      | 0x0C -> double ~little:true
      | 0x0D -> double_array (byte ()) ~little:false
      | 0x0E -> double_array (byte ()) ~little:true
      | 0x0F -> double_array (Int32.to_int (u4 ())) ~little:false
      | 0x07 -> double_array (Int32.to_int (u4 ())) ~little:true
      | 0x16 -> double_array (Int64.to_int (u8 ())) ~little:false
      | 0x17 -> double_array (Int64.to_int (u8 ())) ~little:true
      | 0x18 -> custom ~with_len:true
      | 0x19 | 0x12 -> custom ~with_len:false
      | 0x10 | 0x11 -> raise (Intern_error "input_value: code pointer")
      | n -> raise (Intern_error (Printf.sprintf "input_value: ill-formed message (code 0x%x)" n))
  and block tag size =
    if size = 0 then atom tag
    else begin
      let v = remember (alloc_block c ~tag ~size) in
      for n = 0 to size - 1 do set_field v n (read ()) done;
      (* Objects get fresh ids in the reading runtime. *)
      if tag = 248 && size >= 2 then (set_field v 1 (val_int !next_oid); incr next_oid);
      v
    end in
  read ()

(* The object at [pos] of [s]. *)
let intern c s ~pos =
  let header_len, _, num_objects = intern_header s ~pos in
  intern_value c s ~pos:(pos + header_len) ~num_objects

(* Operand words of each instruction, by opcode (isa/opcode.ml): S switch, C closurerec, and
   P / Q the C calls (the primitive's number is the operand at +1 / +2). *)
let shapes = "00000000100000000011100001000011100021111012C000100011122101012111100001100001100000111S01000PPPPPQ000010000100000000000000000011002222220022200000000011"
let c_call1 = 93
let return_op = 40

(* Point every C call of freshly compiled code at the host (0xFFFF: not a primitive the core
   has), and list its sites with their argument counts. *)
let renumber_code (code : int32 array) =
  let sites = ref [] in
  let rec walk pc =
    if pc < Array.length code then begin
      let op = Int32.to_int code.(pc) in
      let shape = shapes.[op] in
      let length =
        match shape with
        | 'P' ->
          sites := (pc, op - c_call1 + 1, !exe.prims.(Int32.to_int code.(pc + 1))) :: !sites;
          code.(pc + 1) <- 0xFFFFl; 2
        | 'Q' ->
          sites := (pc, Int32.to_int code.(pc + 1), !exe.prims.(Int32.to_int code.(pc + 2))) :: !sites;
          code.(pc + 2) <- 0xFFFFl; 3
        | 'S' -> let n = Int32.to_int code.(pc + 1) in 2 + (n land 0xFFFF) + (n lsr 16)
        | 'C' -> 3 + Int32.to_int code.(pc + 1)
        | ch -> 1 + Char.code ch - Char.code '0' in
      walk (pc + length)
    end in
  walk 0;
  List.rev !sites

(* Output to a channel: the console for the standard ones, else a RAM file. *)
let emit c fd s =
  if fd < ram_base then write_out s
  else begin
    match Hashtbl.find_opt handles fd with
    | Some h -> ram_write h s
    | None -> ignore c
  end;
  Return unit

let run c name (args : int32 array) =
  let arg n = args.(n) in
  let iarg n = int_of (arg n) in
  match name with
  | "caml_sys_open" ->
    let path = string_value (arg 0) in
    let rec flags l = if is_int l then [] else int_of (field l 0) :: flags (field l 1) in
    (match f_open path (flags (arg 1)) with
     | Ok fd -> Return (val_int fd)
     | Error msg -> Raise (sys_error c msg))
  | "caml_sys_close" ->
    f_close (iarg 0); Hashtbl.remove inputs (iarg 0); Return unit
  | "caml_ml_close_channel" ->
    let fd = chan_fd (arg 0) in
    if fd > 2 then f_close fd;
    Hashtbl.remove inputs fd;
    Return unit
  | "caml_sys_file_exists" -> Return (bool (f_exists (string_value (arg 0))))
  | "caml_sys_is_directory" ->
    let path = string_value (arg 0) in
    if f_exists path then Return (bool (f_is_dir path))
    else Raise (sys_error c (path ^ ": No such file or directory"))
  | "caml_sys_is_regular_file" ->
    let path = string_value (arg 0) in
    Return (bool (f_exists path && not (f_is_dir path)))
  | "caml_sys_read_directory" ->
    let strings = List.map (fun e -> string c e) (f_read_dir (string_value (arg 0))) in
    Return (if strings = [] then atom 0 else alloc c ~tag:0 strings)
  | "caml_sys_getcwd" -> Return (string c "/")
  | "caml_sys_isatty" -> Return (bool (iarg 0 <= 2))
  | "caml_channel_descriptor" -> Return (val_int (chan_fd (arg 0)))
  | "caml_ml_input" ->
    let fd = chan_fd (arg 0) in
    let st = input_state fd in
    if available st = 0 then ignore (fill fd st);
    let n = min (iarg 3) (available st) in
    for k = 0 to n - 1 do
      set_byte (arg 1) (iarg 2 + k) (Char.code st.buf.[st.pos + k])
    done;
    st.pos <- st.pos + n;
    Return (val_int n)
  | "caml_ml_input_char" ->
    let fd = chan_fd (arg 0) in
    let st = input_state fd in
    ensure fd st 1;
    if available st = 0 then Raise (end_of_file c)
    else begin
      let ch = st.buf.[st.pos] in
      st.pos <- st.pos + 1;
      Return (val_int (Char.code ch))
    end
  | "caml_ml_input_int" ->
    let fd = chan_fd (arg 0) in
    let st = input_state fd in
    ensure fd st 4;
    if available st < 4 then Raise (end_of_file c)
    else begin
      let v = Int32.to_int (String.get_int32_be st.buf st.pos) in
      st.pos <- st.pos + 4;
      Return (val_int v)
    end
  | "caml_ml_input_scan_line" ->
    (* The length of the line including its newline, or minus what is buffered if none. *)
    let fd = chan_fd (arg 0) in
    let st = input_state fd in
    let rec scan from =
      match String.index_from_opt st.buf from '\n' with
      | Some i -> i - st.pos + 1
      | None ->
        let seen = available st in
        if fill fd st = 0 then - (available st) else scan (st.pos + seen)
    in
    Return (val_int (if available st = 0 && fill fd st = 0 then 0 else scan st.pos))
  | "caml_ml_seek_in" | "caml_ml_seek_in_64" ->
    let fd = chan_fd (arg 0) in
    let st = input_state fd in
    let pos = if name = "caml_ml_seek_in" then iarg 1 else Int64.to_int (int64_value (arg 1)) in
    f_seek fd pos;
    st.buf <- ""; st.pos <- 0; st.offset <- pos; st.eof <- false;
    Return unit
  | "caml_ml_pos_in" -> let st = input_state (chan_fd (arg 0)) in Return (val_int (st.offset - available st))
  | "caml_ml_channel_size" -> Return (val_int (f_size (chan_fd (arg 0))))
  | "caml_alloc_stack" -> alloc_stack c arg
  | "caml_continuation_use_noexc" -> Return (continuation_use (arg 0))
  | "caml_continuation_use_and_update_handler_noexc" ->
    let stack = continuation_use (arg 0) in
    if not (Int32.equal stack null_stack) then begin
      let r = word_of (field (arg 0) 1) in
      poke (r + record_handle_value) (arg 1);
      poke (r + record_handle_exn) (arg 2);
      poke (r + record_handle_effect) (arg 3)
    end;
    Return stack
  | "caml_get_continuation_callstack" -> Return (atom 0)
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
    emit c (chan_fd (arg 0)) (String.sub (string_value (arg 1)) (iarg 2) (iarg 3))
  | "caml_ml_output_char" -> emit c (chan_fd (arg 0)) (String.make 1 (Char.chr (iarg 1 land 0xFF)))
  | "caml_ml_output_int" ->
    let n = Int32.of_int (iarg 1) in
    let b = Bytes.create 4 in
    Bytes.set_int32_be b 0 n;
    emit c (chan_fd (arg 0)) (Bytes.to_string b)
  | "caml_ml_seek_out" | "caml_ml_seek_out_64" ->
    let fd = chan_fd (arg 0) in
    if fd < ram_base then Raise (sys_error c "Illegal seek")
    else begin
      let pos = if name = "caml_ml_seek_out" then iarg 1 else Int64.to_int (int64_value (arg 1)) in
      f_seek fd pos; Return unit
    end
  | "caml_ml_pos_out" | "caml_ml_pos_out_64" ->
    let fd = chan_fd (arg 0) in
    if fd < ram_base then Return (val_int 0)
    else if name = "caml_ml_pos_out" then Return (val_int (Hashtbl.find handles fd).pos)
    else Return (int64 c (Int64.of_int (Hashtbl.find handles fd).pos))
  | "caml_sys_remove" ->
    let path = string_value (arg 0) in
    if Hashtbl.mem ram path then (Hashtbl.remove ram path; Return unit)
    else if fs_exists path then Raise (sys_error c (path ^ ": Read-only file system"))
    else Raise (sys_error c (path ^ ": No such file or directory"))
  | "caml_sys_rename" ->
    let src = string_value (arg 0) and dst = string_value (arg 1) in
    (match Hashtbl.find_opt ram src with
     | Some f -> Hashtbl.remove ram src; Hashtbl.replace ram dst f; Return unit
     | None -> Raise (sys_error c (src ^ ": No such file or directory")))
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
  | "caml_format_int" ->
    let fmt = string_value (arg 0) in
    if fmt = "%d" then Return (string c (string_of_int (iarg 1)))
    else Return (string c (format_word fmt (Int32.of_int (iarg 1))))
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
  | "caml_sys_getenv_opt" ->
    (match getenv (string_value (arg 0)) with
     | Some v -> Return (alloc c ~tag:0 [ string c v ])
     | None -> Return none)
  | "caml_sys_getenv" | "caml_sys_unsafe_getenv" ->
    (match getenv (string_value (arg 0)) with Some v -> Return (string c v) | None -> Raise (not_found c))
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
  (* Bigarrays *)
  | "caml_ba_create" ->
    let dims = arg 2 in
    if size_of dims <> 1 then raise (Unsupported "caml_ba_create: more than one dimension");
    let length = int_of (field dims 0) in
    if length < 0 then Raise (invalid_argument c "Bigarray.create: negative dimension")
    else Return (Bigarray.create c ~kind:(iarg 0) ~layout:(iarg 1) ~length)
  | "caml_ba_get_1" | "caml_ba_unsafe_get_1" ->
    let ba = arg 0 in
    let i = Bigarray.index ba (iarg 1) in
    if i < 0 || i >= Bigarray.length ba then Raise (invalid_argument c "index out of bounds")
    else Return (Bigarray.get c ba i)
  | "caml_ba_set_1" | "caml_ba_unsafe_set_1" ->
    let ba = arg 0 in
    let i = Bigarray.index ba (iarg 1) in
    if i < 0 || i >= Bigarray.length ba then Raise (invalid_argument c "index out of bounds")
    else (Bigarray.set ba i (arg 2); Return unit)
  | "caml_ba_dim_1" | "caml_ba_dim" -> Return (val_int (Bigarray.length (arg 0)))
  | "caml_ba_num_dims" -> Return (val_int 1)
  | "caml_ba_kind" -> Return (val_int (Bigarray.kind (arg 0)))
  | "caml_ba_layout" -> Return (val_int (Bigarray.layout (arg 0)))
  | "caml_ba_blit" ->
    let src = arg 0 and dst = arg 1 in
    let n = Bigarray.length src * Bigarray.element_bytes (Bigarray.kind src) in
    for k = 0 to n - 1 do Bigarray.write dst ~ofs:k ~n:1 (Bigarray.read src ~ofs:k ~n:1) done;
    Return unit
  | "caml_ba_sub" ->
    (* A view sharing the data (blits through it must land). *)
    let ba = arg 0 in
    let kind = Bigarray.kind ba in
    let ofs = Bigarray.index ba (iarg 1) and len = iarg 2 in
    if ofs < 0 || len < 0 || ofs + len > Bigarray.length ba
    then Raise (invalid_argument c "Bigarray.Array1.sub: bad sub-array")
    else begin
      let parent, byte_ofs = Bigarray.resolve ba ~ofs:(ofs * Bigarray.element_bytes kind) in
      Return (alloc c ~tag:0
        [ Bigarray.custom_bigarray_view; val_int kind; val_int (Bigarray.layout ba); val_int len; parent; val_int byte_ofs ])
    end
  | "caml_ba_fill" ->
    let ba = arg 0 in
    for i = 0 to Bigarray.length ba - 1 do Bigarray.set ba i (arg 1) done;
    Return unit
  | "caml_ba_uint8_get16" | "caml_ba_uint8_get32" | "caml_ba_uint8_get64" ->
    let n = if String.ends_with ~suffix:"16" name then 2 else if String.ends_with ~suffix:"32" name then 4 else 8 in
    let ba = arg 0 and i = iarg 1 in
    if i < 0 || i > Bigarray.length ba - n then Raise (invalid_argument c "index out of bounds")
    else begin
      let x = Bigarray.read ba ~ofs:i ~n in
      match n with
      | 2 -> Return (val_int (Int64.to_int x))
      | 4 -> Return (int32_box c ~id:custom_int32 (Int64.to_int32 x))
      | _ -> Return (int64 c x)
    end
  | "caml_ba_uint8_set16" | "caml_ba_uint8_set32" | "caml_ba_uint8_set64" ->
    let n = if String.ends_with ~suffix:"16" name then 2 else if String.ends_with ~suffix:"32" name then 4 else 8 in
    let ba = arg 0 and i = iarg 1 in
    if i < 0 || i > Bigarray.length ba - n then Raise (invalid_argument c "index out of bounds")
    else begin
      let x = match n with 2 -> Int64.of_int (iarg 2) | 4 -> Int64.of_int32 (field (arg 2) 1) | _ -> int64_value (arg 2) in
      Bigarray.write ba ~ofs:i ~n x;
      Return unit
    end
  | "caml_parse_engine" -> Return (Engines.parse_engine ~tables:(arg 0) ~env:(arg 1) ~cmd:(iarg 2) ~arg:(arg 3))
  | "caml_lex_engine" | "caml_new_lex_engine" ->
    (match Engines.lex_engine ~new_:(name = "caml_new_lex_engine") ~tbl:(arg 0) ~start_state:(iarg 1) ~lexbuf:(arg 2) with
     | v -> Return v
     | exception Engines.Failure_lexing_empty_token -> Raise (failure c "lexing: empty token"))
  (* Domains and atomics: one domain *)
  | "caml_domain_dls_compare_and_set" ->
    if Int32.equal (peek 0) (arg 0) then (poke 0 (arg 1); Return (bool true)) else Return (bool false)
  | "caml_ml_domain_id" | "caml_ml_domain_index" -> Return (val_int 0)
  | "caml_recommended_domain_count" | "caml_domain_count" -> Return (val_int 1)
  | "caml_ml_domain_cpu_relax" -> Return unit
  | "caml_atomic_load" -> Return (field (arg 0) 0)
  | "caml_atomic_exchange" ->
    let old = field (arg 0) 0 in
    set_field (arg 0) 0 (arg 1);
    Return old
  | "caml_atomic_cas" ->
    if Int32.equal (field (arg 0) 0) (arg 1) then (set_field (arg 0) 0 (arg 2); Return (bool true))
    else Return (bool false)
  | "caml_atomic_fetch_add" ->
    let old = field (arg 0) 0 in
    set_field (arg 0) 0 (val_int (int_of old + iarg 1));
    Return old
  (* Weak arrays and ephemerons, held strongly *)
  | "caml_weak_create" | "caml_ephe_create" ->
    Return (alloc c ~tag:0 (unit :: ephe_none :: List.init (iarg 0) (fun _ -> ephe_none)))
  | "caml_weak_set" | "caml_ephe_set_key" ->
    let v =
      if name = "caml_ephe_set_key" then arg 2
      else if is_int (arg 2) then ephe_none
      else field (arg 2) 0 in
    set_field (arg 0) (ephe_first_key + iarg 1) v;
    Return unit
  | "caml_ephe_unset_key" -> set_field (arg 0) (ephe_first_key + iarg 1) ephe_none; Return unit
  | "caml_weak_get" | "caml_weak_get_copy" | "caml_ephe_get_key" | "caml_ephe_get_key_copy" ->
    Return (ephe_get c (arg 0) (ephe_first_key + iarg 1))
  | "caml_weak_check" | "caml_ephe_check_key" ->
    Return (bool (not (Int32.equal (field (arg 0) (ephe_first_key + iarg 1)) ephe_none)))
  | "caml_weak_blit" | "caml_ephe_blit_key" ->
    let len = iarg 4 in
    let values = List.init len (fun k -> field (arg 0) (ephe_first_key + iarg 1 + k)) in
    List.iteri (fun k v -> set_field (arg 2) (ephe_first_key + iarg 3 + k) v) values;
    Return unit
  | "caml_ephe_set_data" -> set_field (arg 0) 1 (arg 1); Return unit
  | "caml_ephe_unset_data" -> set_field (arg 0) 1 ephe_none; Return unit
  | "caml_ephe_get_data" | "caml_ephe_get_data_copy" -> Return (ephe_get c (arg 0) 1)
  | "caml_ephe_check_data" -> Return (bool (not (Int32.equal (field (arg 0) 1) ephe_none)))
  | "caml_ephe_blit_data" -> set_field (arg 1) 1 (field (arg 0) 1); Return unit
  (* Finalisers never run: nothing is ever finalised early, which is allowed. *)
  | "caml_final_register" | "caml_final_register_called_without_value" | "caml_final_release" -> Return unit
  | "caml_lazy_read_result" ->
    let v = arg 0 in
    Return (if is_block v && tag_of v = 250 then field v 0 else v)
  | "caml_obj_raw_field" -> Return (field (arg 0) (iarg 1))
  | "caml_obj_set_raw_field" -> set_field (arg 0) (iarg 1) (arg 2); Return unit
  | "caml_obj_add_offset" -> Return (Int32.add (arg 0) (Int32.of_int (iarg 1)))
  | "caml_obj_compare_and_swap" ->
    if Int32.equal (field (arg 0) (iarg 1)) (arg 2) then (set_field (arg 0) (iarg 1) (arg 3); Return (bool true))
    else Return (bool false)
  | "caml_obj_is_shared" -> Return (bool true)
  | "caml_get_public_method" -> Return (public_method (arg 0) (arg 1))
  | "caml_int_as_pointer" -> Return (Int32.sub (arg 0) 1l)
  (* GC and runtime: little to say *)
  | "caml_gc_get" -> Return (alloc c ~tag:0 (List.init 11 (fun _ -> val_int 0)))
  | "caml_gc_set" | "caml_gc_tweak_set" | "caml_ml_gc_ramp_up" | "caml_ml_gc_ramp_down" -> Return unit
  | "caml_gc_stat" | "caml_gc_quick_stat" ->
    let fl = List.init 4 (fun _ -> float c 0.) in
    Return (alloc c ~tag:0 (fl @ List.init 13 (fun _ -> val_int 0)))
  | "caml_gc_tweak_list_active" -> Return (val_int 0)
  | "caml_get_minor_free" -> Return (val_int 0)
  | "caml_memprof_start" | "caml_memprof_stop" | "caml_memprof_discard" -> Return unit
  | "caml_memprof_is_sampling" -> Return (bool false)
  | "caml_ml_debug_info_status" -> Return (val_int 0)
  | "caml_runtime_variant" | "caml_runtime_parameters" -> Return (string c "")
  | "caml_terminfo_rows" -> Return (val_int 24)
  | "caml_xdg_defaults" -> Return (val_int 0)
  | "caml_ml_runtime_events_are_active" -> Return (bool false)
  | "caml_set_parser_trace" -> Return (bool false)
  | "caml_zstd_initialize" -> Return (bool false)
  | "caml_raw_backtrace_length" -> Return (val_int 0)
  | "caml_convert_raw_backtrace" | "caml_get_current_callstack" -> Return (atom 0)
  | "caml_get_global_data" -> Return c.globals
  | "caml_alloc_dummy" ->
    let n = iarg 0 in
    Return (if n = 0 then atom 0 else alloc c ~tag:0 (List.init n (fun _ -> unit)))
  | "caml_alloc_dummy_float" ->
    let n = 2 * iarg 0 in
    Return (if n = 0 then atom 0 else alloc c ~tag:0 (List.init n (fun _ -> unit)))
  | "caml_alloc_dummy_lazy" -> Return (alloc c ~tag:0 [ unit ])
  | "caml_update_dummy" ->
    (* Give the dummy the new value's tag and contents. *)
    let dummy = arg 0 and v = arg 1 in
    if size_of dummy > 0 then begin
      poke (word_of dummy - 1) (header ~size:(size_of dummy) ~tag:(tag_of v));
      for i = 0 to size_of v - 1 do set_field dummy i (field v i) done
    end;
    Return unit
  | "caml_update_dummy_lazy" ->
    let dummy = arg 0 and v = arg 1 in
    let t = if is_int v then 1000 else tag_of v in
    if t = 246 || t = 244 || t = 250 then begin
      poke (word_of dummy - 1) (header ~size:(size_of dummy) ~tag:t);
      for i = 0 to size_of v - 1 do set_field dummy i (field v i) done
    end else begin
      set_field dummy 0 v;
      poke (word_of dummy - 1) (header ~size:1 ~tag:250)
    end;
    Return unit
  | "caml_backtrace_status" -> Return (bool false)
  | "caml_record_backtrace" | "caml_reset_afl_instrumentation" -> Return unit
  | "caml_ml_runtime_events_start" | "caml_ml_runtime_events_pause" | "caml_ml_runtime_events_resume" -> Return unit
  | "caml_sys_system_command" -> Return (val_int 127)
  | "caml_gc_minor_words" -> Return (float c 0.)
  | "caml_gc_counters" -> let a = float c 0. in let b = float c 0. in let d = float c 0. in Return (alloc c ~tag:0 [ a; b; d ])
  | "caml_gc_full_major" | "caml_gc_minor" | "caml_gc_major" | "caml_gc_compaction" | "caml_gc_major_slice" -> Return (val_int 0)
  | "caml_gc_tweak_get" -> Return (val_int 0)
  | "caml_ml_set_buffered" -> set_field (arg 0) 2 (arg 1); Return unit
  | "caml_ml_is_buffered" -> Return (field (arg 0) 2)
  | "caml_ml_condition_new" -> Return (alloc c ~tag:custom_tag [ val_int (Char.code 'm'); val_int 1 ])
  | "caml_ml_condition_signal" | "caml_ml_condition_broadcast" -> Return unit
  | "caml_ml_open_descriptor_in_with_flags" | "caml_ml_open_descriptor_out_with_flags" -> Return (channel c ~fd:(iarg 0))
  | "caml_sys_argv" -> Return (alloc c ~tag:0 [ string c "ae350" ])
  | "caml_sys_get_argv" ->
    let exe = string c "ae350" in
    let argv = alloc c ~tag:0 [ exe ] in
    Return (alloc c ~tag:0 [ exe; argv ])
  | "caml_sys_modify_argv" -> Return unit
  | "caml_sys_temp_dir_name" -> Return (string c "/tmp")
  | "caml_sys_const_standard_library_default" -> Return (string c "/usr/local/lib/ocaml")
  | "caml_sys_get_stdlib_dirs" -> Return (alloc c ~tag:0 [ arg 0; none ])
  | "caml_sys_random_seed" -> Return (alloc c ~tag:0 (List.init 12 (fun _ -> val_int (mcycle () land 0x3FFFFFFF))))
  | "caml_sys_time" | "caml_sys_time_include_children" -> Return (float c (float_of_int (mcycle ()) /. 4e8))
  | "caml_dynlink_open_lib" | "caml_dynlink_lookup_symbol" | "caml_dynlink_add_primitive" ->
    Raise (failure c "dynamic loading of C libraries isn't supported")
  | "caml_dynlink_get_current_libs" -> Return (atom 0)
  | "caml_dynlink_close_lib" | "caml_static_release_bytecode" -> Return unit
  | "caml_check_alignment_bigstring" -> Return (bool (iarg 1 mod iarg 2 = 0))
  | "caml_fill_bigstring" ->
    for k = 0 to iarg 2 - 1 do Bigarray.write (arg 0) ~ofs:(iarg 1 + k) ~n:1 (Int64.of_int (iarg 3 land 0xFF)) done;
    Return unit
  | "caml_compare_bigstring" ->
    let get v off k = Int64.to_int (Bigarray.read v ~ofs:(off + k) ~n:1) in
    let rec go k =
      if k >= iarg 4 then 0
      else match compare (get (arg 0) (iarg 1) k) (get (arg 2) (iarg 3) k) with 0 -> go (k + 1) | r -> r in
    Return (val_int (go 0))
  | "caml_blit_bigstring_to_bigstring" | "caml_blit_string_to_bigstring" | "caml_blit_bigstring_to_string" ->
    let src = arg 0 and src_off = iarg 1 and dst = arg 2 and dst_off = iarg 3 and len = iarg 4 in
    let from_string = name = "caml_blit_string_to_bigstring" and to_bytes = name = "caml_blit_bigstring_to_string" in
    let get k =
      let i = src_off + k in
      if from_string then (Int32.to_int (Int32.shift_right_logical (field src (i / 4)) (8 * (i mod 4)))) land 0xFF
      else Int64.to_int (Bigarray.read src ~ofs:i ~n:1) in
    (* Read everything first: the two may overlap. *)
    let bytes = List.init (max 0 len) get in
    List.iteri (fun k b ->
      if to_bytes then set_byte dst (dst_off + k) b
      else Bigarray.write dst ~ofs:(dst_off + k) ~n:1 (Int64.of_int b)) bytes;
    Return unit
  | "caml_exp2_float" -> Return (float c (Float.exp2 (float_value (arg 0))))
  | "caml_nextafter_float" -> Return (float c (Float.next_after (float_value (arg 0)) (float_value (arg 1))))
  | "caml_marshal_data_size" ->
    let _, data_len, _ = intern_header (string_value (arg 0)) ~pos:(iarg 1) in
    Return (val_int data_len)
  | "caml_input_value_from_bytes" ->
    (match intern c (string_value (arg 0)) ~pos:(iarg 1) with
     | v -> Return v
     | exception Intern_error msg -> Raise (failure c msg))
  | "caml_input_value" ->
    let fd = chan_fd (arg 0) in
    let st = input_state fd in
    (match
       ensure fd st 32;
       let header_len, data_len, num_objects = intern_header st.buf ~pos:st.pos in
       ensure fd st (header_len + data_len);
       if available st < header_len + data_len then raise (Intern_error "input_value: truncated object");
       let v = intern_value c st.buf ~pos:(st.pos + header_len) ~num_objects in
       st.pos <- st.pos + header_len + data_len;
       v
     with
     | v -> Return v
     | exception Intern_error msg ->
       if available st = 0 then Raise (end_of_file c) else Raise (failure c msg))
  | "caml_dynlink_get_bytecode_sections" when not (is_int (peek 2)) -> Return (peek 2)
  | "caml_dynlink_get_bytecode_sections" ->
    let section s = if s = "" then unit else intern c s ~pos:0 in
    let symb = section !exe.symb in
    let crcs = section !exe.crcs in
    let rec list = function
      | [] -> val_int 0
      | x :: rest -> let tail = list rest in alloc c ~tag:0 [ string c x; tail ] in
    let prims = list (Array.to_list !exe.prims) in
    let sections = alloc c ~tag:0 [ symb; crcs; prims; val_int 0 ] in
    poke 2 sections;
    Return sections
  | "caml_realloc_global" ->
    let old = c.globals in
    let actual = size_of old in
    let requested = iarg 0 in
    if requested < actual then Return unit
    else begin
      let n = (requested + 0x100) land lnot 0xFF in
      Set_globals (alloc c ~tag:0 (List.init n (fun k -> if k < actual then field old k else val_int 0)))
    end
  | "caml_reify_bytecode" ->
    (* The code, a char bigarray: [custom_bigarray; kind; layout; length; bytes...], packed
       little-endian like opcodes. *)
    let prog = arg 0 in
    let bytes = int_of (field prog 3) in
    let words = Array.init (bytes / 4) (fun k -> Int64.to_int32 (Bigarray.read prog ~ofs:(4 * k) ~n:4)) in
    let code = Array.append words [| Int32.of_int return_op; 1l |] in
    let base = if !code_top < 0 then !exe.code_words else !code_top in
    let closure =
      alloc c ~tag:closure_tag [ Int32.logor 0x80000000l (Int32.of_int (base lsl 2)); 5l ] in
    let bytecode = alloc c ~tag:251 [ val_int base; val_int (Array.length code) ] in
    let result = alloc c ~tag:0 [ bytecode; closure ] in
    let sites = renumber_code code in
    pending_code := (base, code) :: !pending_code;
    new_sites := List.map (fun (pc, n, name) -> (base + pc, n, name)) sites @ !new_sites;
    code_top := base + Array.length code;
    Return result
  | name -> raise (Unsupported name)
