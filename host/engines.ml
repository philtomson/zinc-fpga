(* The parser and lexer automata of runtime/parsing.c and runtime/lexing.c,
   which ocamlyacc and ocamllex output drive: caml_parse_engine,
   caml_lex_engine and caml_new_lex_engine. They work on OCaml values in
   the board's memory through [read_word] and [write_word]. *)

open! Base
open Zinc_isa

type memory =
  { read_word : int -> int
  ; write_word : int -> int -> unit
  }

let word_of = Layout.word_of_pointer
let field m v n = m.read_word (word_of v + n)
let set_field m v n x = m.write_word (word_of v + n) (x land Layout.mask32)
let int = Layout.int_of_value
let val_int = Layout.val_int

(* Byte [i] of a string, and 16-bit table entries (little-endian), given
   how to read a word of a block. *)
let byte_of word s i = (word s (i / 4) lsr (8 * (i % 4))) land 0xFF
let ushort_of word s i = byte_of word s (2 * i) lor (byte_of word s ((2 * i) + 1) lsl 8)

let short_of word s i =
  let v = ushort_of word s i in
  if v >= 0x8000 then v - 0x10000 else v
;;

let byte m s i = byte_of (field m) s i
let short m s i = short_of (field m) s i

(* Words of the lexer's tables, kept from one host call to the next: a
   lexer is called once a token and reads the same entries again and again.
   The tables never change, but a garbage collection moves blocks and reuses
   their addresses, so [sync] empties the cache after one. Only words of the
   tables themselves are kept, as their neighbours may change. *)
module Lexer_tables = struct
  type t =
    { words : (int, int) Hashtbl.t
    ; mutable collections : int
    }

  (* Words read together, aligned; they cost one round trip. *)
  let line = 64

  let create () = { words = Hashtbl.create (module Int); collections = 0 }

  let clear t =
    Hashtbl.clear t.words;
    t.collections <- 0
  ;;

  (* [collections]: the core's count of garbage collections so far. *)
  let sync t ~collections =
    if collections <> t.collections
    then (
      Hashtbl.clear t.words;
      t.collections <- collections)
  ;;

  (* Word [i] of the block [obj]. *)
  let field t m obj i =
    let first = word_of obj in
    let address = first + i in
    match Hashtbl.find t.words address with
    | Some w -> w
    | None ->
      let header =
        Hashtbl.find_or_add t.words (first - 1) ~default:(fun () -> m.read_word (first - 1))
      in
      let size = Layout.header_size header in
      if i < 0 || i >= size
      then m.read_word address
      else (
        let start = address - (address % line) in
        for a = Int.max first start to Int.min (first + size) (start + line) - 1 do
          Hashtbl.set t.words ~key:a ~data:(m.read_word a)
        done;
        Hashtbl.find_exn t.words address)
  ;;
end

exception Failure_lexing_empty_token

(* --- runtime/parsing.c --- *)

module Tables = struct
  let transl_const = 1
  let transl_block = 2
  let lhs = 3
  let len = 4
  let defred = 5
  let dgoto = 6
  let sindex = 7
  let rindex = 8
  let gindex = 9
  let tablesize = 10
  let table = 11
  let check = 12
end

module Env = struct
  let s_stack = 0
  let v_stack = 1
  let symb_start_stack = 2
  let symb_end_stack = 3
  let stacksize = 4
  let stackbase = 5
  let curr_char = 6
  let lval = 7
  let symb_start = 8
  let symb_end = 9
  let asp = 10
  let rule_len = 11
  let rule_number = 12
  let sp = 13
  let state = 14
  let errflag = 15
end

let errcode = 256

(* Output codes. *)
let read_token = 0
let raise_parse_error = 1
let grow_stacks_1 = 2
let grow_stacks_2 = 3
let compute_semantic_action = 4
let call_error_function = 5

let parse_engine m ~tables ~env ~cmd ~arg =
  let t n = field m tables n in
  let short_t n i = short m (t n) i in
  let e n = field m env n in
  let set_e n x = set_field m env n x in
  let tablesize = int (t Tables.tablesize) in
  let state = ref 0
  and sp = ref 0
  and errflag = ref 0
  and n = ref 0
  and n2 = ref 0 in
  let save () =
    set_e Env.sp (val_int !sp);
    set_e Env.state (val_int !state);
    set_e Env.errflag (val_int !errflag)
  in
  let restore () =
    sp := int (e Env.sp);
    state := int (e Env.state);
    errflag := int (e Env.errflag)
  in
  let curr_char () = int (e Env.curr_char) in
  let in_table n1 x ~expect =
    n2 := n1 + x;
    n1 <> 0 && !n2 >= 0 && !n2 <= tablesize && short_t Tables.check !n2 = expect
  in
  (* The labels of the C code, as functions returning the output code. *)
  let rec loop () =
    n := short_t Tables.defred !state;
    if !n <> 0
    then reduce ()
    else if curr_char () >= 0
    then testshift ()
    else (
      save ();
      read_token)
  and testshift () =
    let c = curr_char () in
    if in_table (short_t Tables.sindex !state) c ~expect:c
    then shift ()
    else if in_table (short_t Tables.rindex !state) c ~expect:c
    then (
      n := short_t Tables.table !n2;
      reduce ())
    else if !errflag > 0
    then recover ()
    else (
      save ();
      call_error_function)
  and recover () =
    if !errflag < 3
    then (
      errflag := 3;
      let rec discard () =
        let state1 = int (field m (e Env.s_stack) !sp) in
        if in_table (short_t Tables.sindex state1) errcode ~expect:errcode
        then shift_recover ()
        else if !sp <= int (e Env.stackbase)
        then raise_parse_error
        else (
          Int.decr sp;
          discard ())
      in
      discard ())
    else if curr_char () = 0
    then raise_parse_error
    else (
      set_e Env.curr_char (val_int (-1));
      loop ())
  and shift () =
    set_e Env.curr_char (val_int (-1));
    if !errflag > 0 then Int.decr errflag;
    shift_recover ()
  and shift_recover () =
    state := short_t Tables.table !n2;
    Int.incr sp;
    if !sp < int (e Env.stacksize)
    then push ()
    else (
      save ();
      grow_stacks_1)
  and push () =
    set_field m (e Env.s_stack) !sp (val_int !state);
    set_field m (e Env.v_stack) !sp (e Env.lval);
    set_field m (e Env.symb_start_stack) !sp (e Env.symb_start);
    set_field m (e Env.symb_end_stack) !sp (e Env.symb_end);
    loop ()
  and reduce () =
    let len = short_t Tables.len !n in
    set_e Env.asp (val_int !sp);
    set_e Env.rule_number (val_int !n);
    set_e Env.rule_len (val_int len);
    sp := !sp - len + 1;
    let lhs = short_t Tables.lhs !n in
    let state1 = int (field m (e Env.s_stack) (!sp - 1)) in
    if in_table (short_t Tables.gindex lhs) state1 ~expect:state1
    then state := short_t Tables.table !n2
    else state := short_t Tables.dgoto lhs;
    if !sp < int (e Env.stacksize)
    then semantic_action ()
    else (
      save ();
      grow_stacks_2)
  and semantic_action () =
    save ();
    compute_semantic_action
  in
  let result =
    match cmd with
    | 0 (* START *) ->
      state := 0;
      sp := int (e Env.sp);
      errflag := 0;
      loop ()
    | 1 (* TOKEN_READ *) ->
      restore ();
      if Layout.is_int arg
      then (
        set_e Env.curr_char (field m (t Tables.transl_const) (int arg));
        set_e Env.lval (val_int 0))
      else (
        let tag = m.read_word (word_of arg - 1) land 0xFF in
        set_e Env.curr_char (field m (t Tables.transl_block) tag);
        set_e Env.lval (field m arg 0));
      testshift ()
    | 2 (* STACKS_GROWN_1 *) ->
      restore ();
      push ()
    | 3 (* STACKS_GROWN_2 *) ->
      restore ();
      semantic_action ()
    | 4 (* SEMANTIC_ACTION_COMPUTED *) ->
      restore ();
      set_field m (e Env.s_stack) !sp (val_int !state);
      set_field m (e Env.v_stack) !sp arg;
      let asp = int (e Env.asp) in
      let end_ = field m (e Env.symb_end_stack) asp in
      set_field m (e Env.symb_end_stack) !sp end_;
      if !sp > asp then set_field m (e Env.symb_start_stack) !sp end_;
      loop ()
    | 5 (* ERROR_DETECTED *) ->
      restore ();
      recover ()
    | c -> failwith (Printf.sprintf "caml_parse_engine: bad command %d" c)
  in
  val_int result
;;

(* --- runtime/lexing.c --- *)

module Lexbuf = struct
  let lex_buffer = 1
  let lex_buffer_len = 2
  let lex_start_pos = 4
  let lex_curr_pos = 5
  let lex_last_pos = 6
  let lex_last_action = 7
  let lex_eof_reached = 8
  let lex_mem = 9
end

module Lextab = struct
  let lex_base = 0
  let lex_backtrk = 1
  let lex_default = 2
  let lex_trans = 3
  let lex_check = 4
  let lex_base_code = 5
  let lex_backtrk_code = 6
  let lex_default_code = 7
  let lex_trans_code = 8
  let lex_check_code = 9
  let lex_code = 10
end

(* The lexer, with ([new_]) or without memory of positions. Raises
   [Failure_lexing_empty_token]. *)
let lex_engine ?tables m ~new_ ~tbl ~start_state ~lexbuf =
  let table_field =
    match tables with
    | Some tables -> Lexer_tables.field tables m
    | None -> field m
  in
  let t n = table_field tbl n in
  let tbyte = byte_of table_field
  and ushort = ushort_of table_field
  and short = short_of table_field in
  let l n = int (field m lexbuf n) in
  let set_l n x = set_field m lexbuf n (val_int x) in
  let mem () = field m lexbuf Lexbuf.lex_mem in
  (* Memory moves for tags (run_tag) and positions (run_mem). *)
  let run ~curr_pos pc =
    let code = t Lextab.lex_code in
    let rec go pc =
      let dst = tbyte code pc in
      if dst <> 0xff
      then (
        let src = tbyte code (pc + 1) in
        let v =
          if src = 0xff
          then (
            match curr_pos with
            | Some p -> val_int p
            | None -> val_int (-1))
          else field m (mem ()) src
        in
        set_field m (mem ()) dst v;
        go (pc + 2))
    in
    go pc
  in
  let state = ref start_state in
  if !state >= 0
  then (
    let curr = l Lexbuf.lex_curr_pos in
    set_l Lexbuf.lex_last_pos curr;
    set_l Lexbuf.lex_start_pos curr;
    set_l Lexbuf.lex_last_action (-1))
  else state := - !state - 1;
  let rec step () =
    let base = short (t Lextab.lex_base) !state in
    if base < 0
    then (
      if new_ then run ~curr_pos:None (ushort (t Lextab.lex_base_code) !state);
      -base - 1)
    else (
      let backtrk = short (t Lextab.lex_backtrk) !state in
      if backtrk >= 0
      then (
        if new_ then run ~curr_pos:None (ushort (t Lextab.lex_backtrk_code) !state);
        set_l Lexbuf.lex_last_pos (l Lexbuf.lex_curr_pos);
        set_l Lexbuf.lex_last_action backtrk);
      let curr = l Lexbuf.lex_curr_pos in
      if curr >= l Lexbuf.lex_buffer_len && field m lexbuf Lexbuf.lex_eof_reached = val_int 0
      then - !state - 1
      else (
        let c =
          if curr >= l Lexbuf.lex_buffer_len
          then 256
          else (
            let ch = byte m (field m lexbuf Lexbuf.lex_buffer) curr in
            set_l Lexbuf.lex_curr_pos (curr + 1);
            ch)
        in
        let pstate = !state in
        if short (t Lextab.lex_check) (base + c) = !state
        then state := short (t Lextab.lex_trans) (base + c)
        else state := short (t Lextab.lex_default) !state;
        if !state < 0
        then (
          set_l Lexbuf.lex_curr_pos (l Lexbuf.lex_last_pos);
          let action = l Lexbuf.lex_last_action in
          if action = -1 then raise Failure_lexing_empty_token else action)
        else (
          if new_
          then (
            let base_code = ushort (t Lextab.lex_base_code) pstate in
            let pc_off =
              if short (t Lextab.lex_check_code) (base_code + c) = pstate
              then ushort (t Lextab.lex_trans_code) (base_code + c)
              else ushort (t Lextab.lex_default_code) pstate
            in
            if pc_off > 0 then run ~curr_pos:(Some (l Lexbuf.lex_curr_pos)) pc_off);
          if c = 256 then set_field m lexbuf Lexbuf.lex_eof_reached (val_int 0);
          step ())))
  in
  val_int (step ())
;;
