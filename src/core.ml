(* The ZINC core: executes OCaml bytecode directly.

   A simple multi-cycle machine, written for clarity rather than speed. Both
   memories are synchronous block RAMs: an address presented in one cycle gives
   its data in the next. Every instruction goes through:

   - [Fetch]: read code[pc].
   - [Decode]: the opcode is available. Read the first operand, code[pc+1], and
     the stack slot the instruction needs, if any.
   - [Execute]: the operand and stack slot are available. Simple instructions
     finish here. Instructions with more operands continue in [Execute2] and
     [Execute3], each of which has the next operand available.

   Instructions that move several words (function application, closures,
   returns) set up a small micro-sequence and let it run:

   - [Copy]: copy [copy_left] words between memory locations (stack to stack,
     or stack to heap), upwards or downwards;
   - [Write]: write up to four (address, value) pairs;
   - then [Fetch] the next instruction, [Jump] through a closure (pc and env
     from the closure in [jump_closure]), or [Return] by popping a return frame.

   Registers follow ocamlrun's interpreter (runtime/interp.c): [pc], [accu],
   [sp], [env], [extra_args] and the allocation pointer [heap]. [pc] holds the
   code address of the current opcode, [sp] the word address of the top of the
   stack. Code pointers are encoded as in [Layout.code_pointer].

   Allocation checks that the block fits in the current semispace. If it
   doesn't, the core runs a copying (Cheney) garbage collector and then
   re-executes the instruction from [Fetch_after_gc]. Since nothing has changed
   at that point, the only roots are accu, env, the globals pointer and the
   stack. If the block still doesn't fit, the core stops with
   [out_of_memory].

   A C primitive the hardware doesn't implement becomes a *host call*: the
   core makes sure [host_reserve] words of heap are free (collecting if
   necessary), then waits in [Host_call] with [host_call] set. The host reads
   the arguments (accu, then the stack from sp) and anything they point to,
   runs the primitive, may allocate up to [host_reserve] words at [heap], and
   then pulses [host_continue] with the result and the new heap pointer.

   An opcode that isn't implemented stops the core with [unimplemented] set and
   [opcode] showing which one it was. *)

open! Base
open Hardcaml
open Signal

let w = Layout.word_bits

module I = struct
  type 'a t =
    { clock : 'a
    ; clear : 'a
    ; start : 'a
    ; init_sp : 'a [@bits 32] (* word address *)
    ; init_heap : 'a [@bits 32] (* word address *)
    ; init_env : 'a [@bits 32] (* value *)
    ; init_globals : 'a [@bits 32] (* value *)
    ; code_q : 'a [@bits 32] (* code[code_raddr] of the previous cycle *)
    ; data_q : 'a [@bits 32] (* data[data_raddr] of the previous cycle *)
    ; stall : 'a (* memory isn't ready: hold every register *)
    ; host_continue : 'a (* finish a host call ... *)
    ; host_result : 'a [@bits 32] (* ... with this result in accu *)
    ; host_heap : 'a [@bits 32] (* ... and this heap pointer *)
    ; host_raise : 'a (* or raise the exception in [host_result] *)
    ; host_retry : 'a (* or run it again with [host_result] words reserved *)
    ; host_set_globals : 'a (* during a host call: globals <- [host_result] *)
    }
  [@@deriving hardcaml]
end

module O = struct
  type 'a t =
    { running : 'a
    ; halted : 'a
    ; unimplemented : 'a
    ; uncaught : 'a (* stopped on an exception with no handler *)
    ; out_of_memory : 'a (* the heap is full even after a collection *)
    ; collections : 'a [@bits 32] (* garbage collections so far *)
    ; globals : 'a [@bits 32] (* the global data block: it moves when collected *)
    ; host_call : 'a (* waiting for the host to run a C primitive *)
    ; heap : 'a [@bits 32] (* allocation pointer (word address) *)
    ; host_reserved : 'a [@bits 32] (* heap words reserved for this host call *)
    ; at_instruction : 'a (* high for one cycle as each instruction starts *)
    ; pc : 'a [@bits 32]
    ; accu : 'a [@bits 32]
    ; sp : 'a [@bits 32]
    ; stack_high : 'a [@bits 32] (* the current stack's high end (its record) *)
    ; env : 'a [@bits 32]
    ; opcode : 'a [@bits 8]
    ; code_raddr : 'a [@bits 32] (* word addresses; all ones: no read *)
    ; data_raddr : 'a [@bits 32]
    ; data_we : 'a
    ; data_waddr : 'a [@bits 32]
    ; data_wdata : 'a [@bits 32]
    }
  [@@deriving hardcaml]
end

module State = struct
  type t =
    | Idle
    | Fetch
    | Decode
    | Execute
    | Execute2
    | Execute3
    | Memory
    | Load
    | Multiply1
    | Multiply2
    | Multiply3
    | Block_fields
    | Copy
    | Write
    | Jump
    | Jump_target
    | Return0
    | Return1
    | Return2
    | Return3
    | Restart_header
    | Restart_env
    | Rec_next
    | Rec_entry
    | Raise
    | Raise0
    | Raise1
    | Raise2
    | Raise3
    | Raise4
    | Fiber_parent
    | Parent0
    | Parent1
    | Parent2
    | Parent3
    | Parent4
    | Perform1
    | Perform2
    | Resume1
    | Resume2
    | Resume3
    | Resume4
    | Resume5
    | Resume6
    | Reperform1
    | Reperform2
    | Reperform3
    | Method_meths
    | Method_count
    | Method_loop
    | Method_compare
    | Method_found
    | Reperform_read
    | Reperform_unhandled
    | Gc_slot
    | Gc_slot_live
    | Gc_slot_sp
    | Divide
    | Divide_done
    | Switch_tag
    | Switch_read
    | Switch_entry
    | Offsetref
    | Vectlength
    | Setvectitem
    | Setbyte_value
    | Setbyte_write
    | Copy_string
    | Gc_start
    | Fwd_check
    | Fwd_header
    | Fwd_reread
    | Fwd_forwarded
    | Fwd_copy
    | Fwd_mark_header
    | Fwd_mark_field
    | Fwd_return
    | Gc_stack_read
    | Gc_stack_value
    | Scan_header
    | Scan_block
    | Scan_field_read
    | Scan_field_value
    | Scan_next_field
    | Gc_done
    | Fetch_after_gc
    | Host_call
    | Prim_string_header
    | Prim_string_read
    | Prim_string_last
    | Prim_byte_header
    | Prim_byte_last
    | Prim_byte_check
    | Blit_dst
    | Blit_dst_offset
    | Blit_len
    | Blit_check_src
    | Blit_check_dst
    | Blit_go
    | Fill_len
    | Fill_byte
    | Blit_loop
    | Box_a1
    | Box_a2
    | Box_b1
    | Box_b2
    | Box_compute
    | Box_mul
    | Box_div
    | Box_div_done
    | Box_result
    | Blit_src_word
    | Blit_dst_word
    | Prim_array_get
    | Prim_array_set
    | Prim_array_set_value
    | Ba_custom
    | Ba_kind
    | Ba_layout
    | Ba_length
    | Ba_check
    | Swap_lo
    | Swap_hi
    | Num_custom
    | Num_length
    | Num_trim
    | Num_check
    | Num_w0
    | Num_w1
    | Num_w2
    | Num_get
    | Num_value
    | Num_box
    | Num_lo
    | Num_hi
    | Num_write0
    | Num_write1
    | Num_write2
    | Make_start
    | Make_header
    | Make_alloc
    | Make_fill
    | Dummy_alloc
    | Update_header
    | Update_value
    | Ba_new_dims
    | Ba_new_header
    | Ba_new_length
    | Ba_new_alloc
    | Ba_new_fill
    | Floatblock_element
    | Floatblock_lo
    | Floatblock_hi
    | Floatblock_next
    | Getfloat_read
    | Getfloat_lo
    | Getfloat_hi
    | Setfloat_read
    | Setfloat_lo
    | Setfloat_hi
    | Cmp_item
    | Cmp_long_block
    | Cmp_block_long
    | Cmp_header1
    | Cmp_header2
    | Cmp_push0
    | Cmp_push1
    | Cmp_push2
    | Cmp_push3
    | Cmp_descend
    | Cmp_field1
    | Cmp_field2
    | Cmp_next
    | Cmp_next_index
    | Cmp_next_size
    | Cmp_next_v1
    | Cmp_next_v2
    | Cmp_string_length1
    | Cmp_string_length2
    | Cmp_string_word
    | Cmp_string_w1
    | Cmp_string_w2
    | Cmp_double
    | Cmp_double_lo1
    | Cmp_double_hi1
    | Cmp_double_lo2
    | Cmp_double_hi2
    | Cmp_custom1
    | Cmp_custom2
    | Cmp_boxed_lo1
    | Cmp_boxed_hi1
    | Cmp_boxed_lo2
    | Cmp_boxed_hi2
    | Cmp_done
    | Hash_seed
    | Hash_obj
    | Hash_loop
    | Hash_value
    | Hash_dispatch
    | Hash_header
    | Hash_forward
    | Hash_object
    | Hash_custom
    | Hash_custom_lo
    | Hash_custom_hi
    | Hash_closinfo
    | Hash_closure_field
    | Hash_closure_read
    | Hash_enqueue
    | Hash_enqueue_write
    | Hash_string_last
    | Hash_string_word
    | Hash_string_read
    | Hash_string_tail
    | Hash_string_length
    | Hash_double_lo
    | Hash_double_hi
    | Hash_double_array
    | Mix1
    | Mix2
    | Mix3
    | Hash_final1
    | Hash_final2
    | Hash_final3
    | Halted
  [@@deriving compare, enumerate, sexp_of]
end

(* Where caml_hash's mix subroutine returns to. *)
module Mix_return = struct
  let loop = 0
  let redispatch = 1
  let closinfo = 2
  let closure_field = 3
  let enqueue = 4
  let string_word = 5
  let string_length = 6
  let double_hi = 7
  let double_done = 8
end

(* Where a micro-sequence goes when it has finished. *)
(* Where the collector's forwarding subroutine returns to. *)
module Gc_return = struct
  let accu = 0
  let env = 1
  let globals = 2
  let stack = 3
  let field = 4
end

module After = struct
  let fetch = 0
  let jump = 1
  let return = 2
  let closurerec = 3 (* more functions of a CLOSUREREC to fill in *)
  let perform = 4 (* the second half of PERFORM's writes *)
  let parent = 5 (* switch to the parent stack *)
  let reperform = 6 (* REPERFORMTERM's last write, then the parent *)
  let resume = 7 (* switch to the resumed stack *)
end

let op o = of_int ~width:8 (Opcode.to_int o)
let nth base n = op (Option.value_exn (Opcode.of_int (Opcode.to_int base + n)))
let val_int n = of_int ~width:w (Layout.val_int n)
let val_unit = val_int 0
let val_bool b = mux2 b (val_int 1) (val_int 0)

(* Tagged integer arithmetic, as in runtime/caml/mlvalues.h. *)
let long_val v = sra v 1
let val_long n = sll n 1 |: one w

(* Pointers are byte addresses; memory is word-addressed. *)
let word_of v = srl v 2
let pointer word = sll word 2
let code_pointer pc = of_int ~width:w Layout.code_pointer_base |: sll pc 2
let pc_of_code_pointer v = uresize (sel_bottom (srl v 2) Layout.code_bits) w
let header ~size ~tag = sll size 10 |: tag
let closure_tag = of_int ~width:w Layout.closure_tag
let closinfo ~delta = of_int ~width:w (Layout.closinfo ~arity:0 ~delta)

(* Make_closinfo(0, delta) for a [delta] known only at run time. *)
let closinfo_of delta = sll delta 1 |: one w
let infix_tag = of_int ~width:w Layout.infix_tag

(* The lowest sp an instruction may start with: the bottom of the stack plus
   room for the largest single push (RESTART re-pushing its arguments). A
   fiber's stack, much smaller, keeps less in reserve. *)
let main_limit (l : Layout.t) = Layout.stack_top l - Layout.main_stack_words l + 256
let fiber_margin = 64

let limit_of (l : Layout.t) r =
  mux2
    (r ==:. Layout.main_record l)
    (of_int ~width:w (main_limit l))
    (r +:. (Layout.record_words - l.fiber_words + fiber_margin))
;;

let stack_handle r = pointer r +:. 1

(* The record of fiber slot [s], or of the main stack for s = fiber_slots. *)
let record_of_slot (l : Layout.t) s =
  let log2 = Int.ceil_log2 l.fiber_words in
  assert (1 lsl log2 = l.fiber_words);
  mux2
    (s ==:. l.fiber_slots)
    (of_int ~width:w (Layout.main_record l))
    (of_int ~width:w (Layout.fiber_base l - Layout.record_words) +: sll (s +:. 1) log2)
;;

(* Heap words a host call may allocate. *)
let host_reserve = 256

let create ~(layout : Layout.t) ?(semispace_words = Layout.semispace_words layout) (i : _ I.t)
  : _ O.t
  =
  let l = layout in
  assert ((2 * semispace_words) + Layout.heap_start <= Layout.fiber_base l);
  let limit_of = limit_of l
  and record_of_slot = record_of_slot l
  and main_limit = main_limit l in
  let open Always in
  let spec = Reg_spec.create ~clock:i.clock ~clear:i.clear () in
  (* While the memory stalls, nothing changes: every register keeps its
     value and the same requests go out again until they're served. *)
  let enable = ~:(i.stall) in
  let sm = State_machine.create ~enable (module State) spec in
  let vreg ~width = Variable.reg ~enable spec ~width in
  let reg () = vreg ~width:w in
  let flag () = vreg ~width:1 in
  let pc = reg () in
  let accu = reg () in
  let sp = reg () in
  let env = reg () in
  let extra_args = reg () in
  let heap = reg () in
  let globals = reg () in
  let opcode = vreg ~width:8 in
  let unimplemented = flag () in
  let uncaught = flag () in
  (* The current exception handler as an offset (in words, <= 0) from the top
     of the stack, or 1 when there is none: domain_state->trap_sp_off. *)
  let trap_off = reg () in
  (* Effects, as in runtime/interp.c: the current stack's record (its high
     end) and the lowest sp an instruction may start with there. *)
  let cur_rec = reg () in
  let cur_limit = reg () in
  (* A stack switch in progress: the stack being left and the one being
     entered, which handler to call there (0 handle_value, 1 handle_exn,
     2 handle_effect), the continuation, RESUME's function, argument and
     last fiber, and RESUMETERM or REPERFORMTERM's frame size. [fx_raise]:
     resume by raising [fx_arg] (an unhandled REPERFORMTERM); [fx_unhandled]:
     the host is preparing that. *)
  (* GETPUBMET and GETDYNMET: the object's method table and the binary
     search's bounds and midpoint. *)
  let m_meths = reg () in
  let m_li = reg () in
  let m_hi = reg () in
  let m_mi = reg () in
  let fx_old = reg () in
  let fx_parent = reg () in
  let fx_kind = vreg ~width:2 in
  let fx_cont = reg () in
  let fx_fn = reg () in
  let fx_arg = reg () in
  let fx_tail = reg () in
  let fx_n = reg () in
  let fx_raise = flag () in
  let fx_unhandled = flag () in
  let oo_id = reg () in
  (* CLOSUREREC with several functions: the block, the function being filled
     in and its field offset (3i), the table of code offsets, and envofs. *)
  let rec_blk = reg () in
  let rec_i = reg () in
  let rec_n = reg () in
  let rec_k = reg () in
  let rec_table = reg () in
  let rec_envofs = reg () in
  (* DIVINT and MODINT: a shift-and-subtract divider on magnitudes. *)
  let div_n = reg () in
  let div_d = reg () in
  let div_q = reg () in
  let div_r = reg () in
  let div_count = vreg ~width:6 in
  let div_negative_q = flag () in
  let div_negative_r = flag () in
  let div_mod = flag () in
  (* SWITCH: number of integer cases, and the table index. *)
  let switch_nint = reg () in
  let switch_index = reg () in
  (* Byte access: which byte of the word (little-endian), and the value. *)
  let byte_lane = vreg ~width:2 in
  let byte_value = vreg ~width:8 in
  let load_byte = flag () in
  (* Bounds-checked byte access: a store rather than a load. *)
  let prim_store = flag () in
  (* caml_blit_string/bytes, and Cstruct's copies and fill: byte addresses,
     bytes left, direction. *)
  let bl_src = reg () in
  let bl_dst = reg () in
  let bl_len = reg () in
  let bl_down = flag () in
  (* Which side is a bigarray (its data is past four words), whether to fill
     rather than copy, the destination block and the arguments to pop. *)
  let bl_src_ba = flag () in
  let bl_dst_ba = flag () in
  let bl_fill = flag () in
  let bl_obj = reg () in
  let bl_pop = reg () in
  (* Boxed integers (Primitive.Boxed): kind and operation, the second
     operand's value, both operands as 64 bits (32-bit kinds sign-extended),
     partial products, a 64-bit divider and the result. *)
  let bx_kind = vreg ~width:2 in
  let bx_op = vreg ~width:5 in
  let bx_b = reg () in
  let a_lo = reg ()
  and a_hi = reg ()
  and b_lo = reg ()
  and b_hi = reg () in
  let bx_p0 = vreg ~width:64 in
  let bx_p1 = reg ()
  and bx_p2 = reg () in
  let bx_r = vreg ~width:64 in
  let dv_n = vreg ~width:64
  and dv_d = vreg ~width:64
  and dv_q = vreg ~width:64
  and dv_r = vreg ~width:64 in
  let dv_count = vreg ~width:7 in
  let dv_negq = flag ()
  and dv_negr = flag () in
  let raise_after_load = flag () in
  (* Garbage collector. The current semispace is [from_lo, from_hi); the other
     is [to_lo, to_hi), and they swap after each collection. [fv] is the value
     being forwarded, [fwd_offset] the offset of an infix pointer within its
     closure. *)
  let from_lo = reg () in
  let from_hi = reg () in
  let to_lo = reg () in
  let to_hi = reg () in
  let to_free = reg () in
  let fv = reg () in
  let fwd_offset = reg () in
  let fwd_header = reg () in
  let fwd_new = reg () in
  let gc_ret = vreg ~width:3 in
  let gc_index = reg () in
  let gc_end = reg () in
  let gc_slot = reg () in
  let scan = reg () in
  let scan_field = reg () in
  let scan_end = reg () in
  let gc_rd = reg () in
  let gc_wr = reg () in
  let gc_left = reg () in
  let gc_pending = flag () in
  let retrying = flag () in
  let out_of_memory = flag () in
  let collections = reg () in
  (* A host call in progress: stack words to pop and instruction length. *)
  let host_pop = reg () in
  let host_length = reg () in
  let host_need = reg () in
  (* Hardware primitives: an array index, or a string's size in words. *)
  let prim_index = reg () in
  (* Whether a primitive's operands so far are ones the core handles. *)
  let prim_ok = flag () in
  (* A 2, 4 or 8-byte access to a bigarray: the size (0, 1, 2), the three
     words it may touch, and a value to store. [Swap] states use the size
     too. *)
  let num_size = vreg ~width:2 in
  (* A byte access is to a string or bytes (with a 2, 4 or 8-byte size, in
     [num_size]), not to a bigarray. *)
  let num_object = flag () in
  (* [Make_fill] is for [Array.make], which pops an argument at the end. *)
  let fill_pop = flag () in
  let num_w0 = reg () in
  let num_w1 = reg () in
  let num_w2 = reg () in
  let num_lo = reg () in
  let num_hi = reg () in
  (* caml_hash (runtime/hash.c): the rolling hash, values still to count,
     queue limit and positions (the queue is scratch space at [heap]), the
     value being hashed with its size, loop index and end, string length, a
     temporary, a double's address, and the mix subroutine's input, product
     and return point. *)
  let h_hash = reg () in
  let h_num = reg () in
  let h_sz = reg () in
  let h_rd = reg () in
  let h_wr = reg () in
  let h_v = reg () in
  let h_size = reg () in
  let h_idx = reg () in
  let h_end = reg () in
  let h_len = reg () in
  let h_tmp = reg () in
  let h_daddr = reg () in
  let h_int64 = flag () in
  let h_darr = flag () in
  let mix_d = reg () in
  let mix_p = reg () in
  let mix_ret = vreg ~width:4 in
  (* Flat float blocks: the block, the element being copied and the count,
     and the boxed float it comes from (or, for GETFLOATFIELD and
     SETFLOATFIELD, the flat field's address). *)
  (* caml_compare: the values being compared, their tags and sizes, the work
     stack depth (entries of 4 words at [heap]) and the current entry,
     indices, string lengths, temporaries, the kind of comparison (0 compare,
     1 equal, 2 notequal, 3 lessthan, 4 lessequal, 5 greaterthan,
     6 greaterequal) and the result. *)
  let c_v1 = reg () in
  let c_v2 = reg () in
  let c_t1 = reg () in
  let c_s1 = reg () in
  let c_s2 = reg () in
  let c_sp = reg () in
  let c_top = reg () in
  let c_idx = reg () in
  let c_n = reg () in
  let c_len1 = reg () in
  let c_len2 = reg () in
  let c_w1 = reg () in
  let c_lo1 = reg () in
  let c_hi1 = reg () in
  let c_lo2 = reg () in
  let c_int64 = flag () in
  let c_kind = vreg ~width:3 in
  let c_res = reg () in
  let c_unordered = flag () in
  let fb_blk = reg () in
  let fb_i = reg () in
  let fb_n = reg () in
  let fb_src = reg () in
  (* Operands kept for [Execute2] and [Execute3]. *)
  let arg1 = reg () in
  let arg2 = reg () in
  (* A memory access whose address depends on the instruction's operand is
     done a cycle later, from registers: the operand comes straight out of the
     code RAM, and adding it to sp or globals in the same cycle as addressing
     the data RAM was the critical path (11 ns). [load_field] chains a second
     load, for GETGLOBALFIELD. *)
  let mem_addr = reg () in
  let mem_wdata = reg () in
  let mem_store = flag () in
  let load_field = flag () in
  let field_offset = reg () in
  (* MULINT is pipelined: operands, product and a second product register, so
     that synthesis can put all three inside the DSP blocks. Without this, the
     path from the stack RAM through two cascaded DSPs to [accu] took 15.6 ns
     on Vivado, against a 10 ns clock. *)
  let mul_a = reg () in
  let mul_b = reg () in
  let mul_p1 = reg () in
  let mul_p2 = reg () in
  (* MAKEBLOCK in progress: header word address, size, next field. *)
  let blk = reg () in
  let blk_size = reg () in
  let blk_field = reg () in
  (* The micro-sequence: copy, then writes, then [after]. *)
  let copy_rd = reg () in
  let copy_wr = reg () in
  let copy_left = reg () in
  let copy_down = flag () in
  let copy_pending = flag () in
  let wr_addr = Array.init 4 ~f:(fun _ -> reg ()) in
  let wr_val = Array.init 4 ~f:(fun _ -> reg ()) in
  let wr_count = vreg ~width:3 in
  let wr_index = vreg ~width:3 in
  let after = vreg ~width:3 in
  let jump_closure = reg () in
  (* Memory ports, driven from the state machine below. An address of all
     ones means no read this cycle. *)
  let wire width = Variable.wire ~default:(zero width) in
  let no_read = ones w in
  let code_raddr = Variable.wire ~default:no_read in
  let data_raddr = Variable.wire ~default:no_read in
  let data_we = Variable.wire ~default:gnd in
  let data_waddr = wire w in
  let data_wdata = wire w in
  let running = ~:(sm.is Idle) &: ~:(sm.is Halted) &: ~:(sm.is Host_call) in
  let code_q = i.code_q in
  let data_q = i.data_q in
  (* Operand and stack top, valid in [Execute]. *)
  let arg = code_q in
  let stk = data_q in
  let write addr data = [ data_we <-- vdd; data_waddr <-- addr; data_wdata <-- data ] in
  let push = write (sp.value -:. 1) accu.value @ [ sp <-- sp.value -:. 1 ] in
  let next n = [ pc <-- pc.value +:. n; sm.set_next Fetch ] in
  (* Read [addr] and move it into the accumulator in [Load]. *)
  let load addr = [ data_raddr <-- addr; sm.set_next Load ] in
  (* The same, and a store, via the [Memory] state, for operand-derived
     addresses. *)
  let load_late addr = [ mem_addr <-- addr; mem_store <--. 0; sm.set_next Memory ] in
  let store_late addr data =
    [ mem_addr <-- addr; mem_wdata <-- data; mem_store <--. 1; sm.set_next Memory ]
  in
  (* Start a micro-sequence: copy [count] words from [src] to [dst] (if
     [copy] is given), then perform [writes], then go to [after_]. *)
  let sequence ?copy ?(writes = []) after_ =
    let copy =
      match copy with
      | None -> [ copy_left <--. 0 ]
      | Some (`Up, src, dst, count) ->
        [ copy_rd <-- src; copy_wr <-- dst; copy_left <-- count; copy_down <--. 0 ]
      | Some (`Down, src, dst, count) ->
        (* Highest word first, for overlapping copies to higher addresses. *)
        [ copy_rd <-- src +: count -:. 1
        ; copy_wr <-- dst +: count -:. 1
        ; copy_left <-- count
        ; copy_down <--. 1
        ]
    in
    assert (List.length writes <= 4);
    copy
    @ List.concat_mapi writes ~f:(fun n (addr, value) ->
      [ wr_addr.(n) <-- addr; wr_val.(n) <-- value ])
    @ [ wr_count <--. List.length writes
      ; wr_index <--. 0
      ; copy_pending <--. 0
      ; after <--. after_
      ; sm.set_next Copy
      ]
  in
  let finish_sequence =
    switch
      after.value
      [ of_int ~width:3 After.fetch, [ sm.set_next Fetch ]
      ; of_int ~width:3 After.jump, [ sm.set_next Jump ]
      ; of_int ~width:3 After.return, [ sm.set_next Return0 ]
      ; of_int ~width:3 After.closurerec, [ sm.set_next Rec_next ]
      ; of_int ~width:3 After.perform, [ sm.set_next Perform2 ]
      ; of_int ~width:3 After.parent, [ sm.set_next Parent0 ]
      ; of_int ~width:3 After.reperform, [ sm.set_next Reperform3 ]
      ; of_int ~width:3 After.resume, [ sm.set_next Resume3 ]
      ]
  in
  (* Decode: the stack slot each instruction reads, relative to sp. The
     opcode arrives late in the cycle (straight from the code RAM), so rather
     than adding the offset to sp after decoding, compute sp+0 .. sp+7 in
     parallel and let the opcode only select one. *)
  let stack_read_address opc =
    let offset =
      List.init 8 ~f:(fun n -> nth ACC0 n, n)
      @ List.init 7 ~f:(fun n -> nth PUSHACC1 n, n)
      @ [ op POPTRAP, 1 ]
      |> List.fold ~init:(zero 3) ~f:(fun acc (o, n) ->
        mux2 (opc ==: o) (of_int ~width:3 n) acc)
    in
    (* [keep] stops Vivado sharing the eight adders as sp + mux(offset), which
       put a carry chain back after the opcode. *)
    mux
      offset
      (List.init 8 ~f:(fun n ->
         add_attribute (wireof (sp.value +:. n)) (Rtl_attribute.Vivado.keep true)))
  in
  let consts base f = List.init 4 ~f:(fun n -> nth base n, f n) in
  (* Binary integer operations: accu <- accu op *sp++. *)
  let binop f = [ accu <-- f accu.value stk; sp <-- sp.value +:. 1 ] @ next 1 in
  (* Allocation of [words] words (header included): collect first if they
     don't fit, and give up if they still don't after a collection. *)
  let allocate ~words body =
    [ if_
        (heap.value +: words >: from_hi.value)
        [ if_ retrying.value [ out_of_memory <--. 1; sm.set_next Halted ] [ sm.set_next Gc_start ] ]
        body
    ]
  in
  (* Word [k] of the three a store touches, with its bytes merged in. *)
  let num_merged k =
    let at_lane x =
      mux byte_lane.value (List.init 4 ~f:(fun n -> sll (uresize x 96) (8 * n)))
    in
    let value = at_lane (num_hi.value @: num_lo.value) in
    let mask =
      at_lane (mux num_size.value (List.map [ 0xFFFF; 0xFFFF_FFFF; -1 ] ~f:(of_int ~width:64)))
    in
    let word x = x.:[(32 * k) + 31, 32 * k] in
    let old = (List.nth_exn [ num_w0; num_w1; num_w2 ] k).Variable.value in
    old &: ~:(word mask) |: (word value &: word mask)
  in
  (* Start MIX(h, d), returning to [ret] afterwards. *)
  let mix d ret = [ mix_d <-- d; mix_ret <--. ret; sm.set_next Mix1 ] in
  let rotl x n = sll x n |: srl x (w - n) in
  let is_primitive id prims =
    List.fold prims ~init:gnd ~f:(fun acc p -> acc |: (id ==:. Primitive.id p))
  in
  (* The comparison kind of a compare primitive, or 7 if [id] isn't one. *)
  let compare_kind id =
    List.fold
      Primitive.
        [ Compare, 0; Equal, 1; Notequal, 2; Lessthan, 3; Lessequal, 4; Greaterthan, 5
        ; Greaterequal, 6; String_compare, 0; String_equal, 1; String_notequal, 2
        ; String_lessthan, 3; String_lessequal, 4; String_greaterthan, 5
        ; String_greaterequal, 6 ]
      ~init:(of_int ~width:4 7)
      ~f:(fun acc (p, k) -> mux2 (id ==:. Primitive.id p) (of_int ~width:4 k) acc)
  in
  (* Boxed integers: is [id] one, and the sequence that starts it. *)
  let boxed_ids = 32 * List.length Primitive.Boxed.all_of_kind in
  let is_boxed id = (id >=:. Primitive.Boxed.base) &: (id <:. Primitive.Boxed.base + boxed_ids) in
  let box_op o = of_int ~width:5 (Primitive.Boxed.op_index o) in
  let box_kind k = of_int ~width:2 (Primitive.Boxed.kind_index k) in
  let op_is ops = List.fold ops ~init:gnd ~f:(fun acc o -> acc |: (bx_op.value ==: box_op o)) in
  let kind64 = bx_kind.value ==: box_kind Int64 in
  let sext x = mux2 (msb x) (ones w) (zero w) in
  let binary = op_is Primitive.Boxed.[ Add; Sub; Mul; Div; Mod; And; Or; Xor; Shift_left; Shift_right; Shift_right_unsigned; Compare ] in
  let shift = op_is Primitive.Boxed.[ Shift_left; Shift_right; Shift_right_unsigned ] in
  (* The first operand is this kind's box, unless it's an int (of_int) or a
     32-bit box (of_int32, of_nativeint). *)
  let src64 = kind64 &: ~:(op_is Primitive.Boxed.[ Of_int32; Of_nativeint ]) in
  let boxed_start id =
    let k = id -:. Primitive.Boxed.base in
    let op = sel_bottom k 5 in
    [ bx_kind <-- k.:[6, 5]
    ; bx_op <-- op
    ; bx_b <-- stk
    ; if_
        (op ==: box_op Of_int)
        [ a_lo <-- long_val accu.value
        ; a_hi <-- sext (long_val accu.value)
        ; sm.set_next Box_compute
        ]
        [ data_raddr <-- word_of accu.value +:. 1; sm.set_next Box_a1 ]
    ]
  in
  (* After the first operand: the second, if any. *)
  let box_after_a =
    [ if_
        binary
        [ if_
            shift
            [ b_lo <-- long_val bx_b.value
            ; b_hi <-- sext (long_val bx_b.value)
            ; sm.set_next Box_compute
            ]
            [ data_raddr <-- word_of bx_b.value +:. 1; sm.set_next Box_b1 ]
        ]
        [ sm.set_next Box_compute ]
    ]
  in
  (* Hand a C call with [nargs] arguments (accu and the stack) to the host. *)
  let host_call ~nargs ~length =
    allocate
      ~words:host_need.value
      [ host_pop <-- nargs -:. 1; host_length <--. length; sm.set_next Host_call ]
  in
  (* caml_compare's helpers. Only compare itself is total (NaN = NaN). The
     work stack has 64 entries of 4 words in the 256 reserved words. *)
  let cmp_stack_entries = 64 in
  let cmp_total = c_kind.value ==:. 0 in
  let cmp_top = heap.value +: sll c_sp.value 2 in
  let cmp_top_below = heap.value +: sll (c_sp.value -:. 1) 2 in
  let cmp_result r = [ c_res <-- r; c_unordered <--. 0; sm.set_next Cmp_done ] in
  let cmp_fallback = host_call ~nargs:(of_int ~width:w 2) ~length:2 in
  (* Start a block of [size] fields with tag [tag]: write its header now and
     the fields in [Block_fields]. Field 0 is the accumulator, the rest are
     popped from the stack. *)
  let make_block ~size ~tag ~length =
    write heap.value (header ~size ~tag:(uresize tag w))
    @ [ blk <-- heap.value
      ; blk_size <-- size
      ; blk_field <--. 0
      ; heap <-- heap.value +: size +:. 1
      ; pc <-- pc.value +:. length
      ; sm.set_next Block_fields
      ]
  in
  (* APPLY1-3: slide the [n] arguments down three slots and put a return frame
     (return address, env, extra_args) above them. *)
  let apply n =
    let base = sp.value -:. 3 in
    sequence
      ~copy:(`Up, sp.value, base, of_int ~width:w n)
      ~writes:
        [ base +:. n, code_pointer (pc.value +:. 1)
        ; base +:. (n + 1), env.value
        ; base +:. (n + 2), val_long extra_args.value
        ]
      After.jump
    @ [ sp <-- base; extra_args <--. n - 1; jump_closure <-- accu.value ]
  in
  (* APPTERM: slide [nargs] arguments to the top of the current frame of
     [slotsize] words, discarding the rest, and jump. *)
  let appterm ~nargs ~slotsize =
    let new_sp = sp.value +: slotsize -: nargs in
    sequence ~copy:(`Down, sp.value, new_sp, nargs) After.jump
    @ [ sp <-- new_sp
      ; extra_args <-- extra_args.value +: nargs -:. 1
      ; jump_closure <-- accu.value
      ]
  in
  (* CLOSURE and CLOSUREREC: a closure block whose first function's code
     pointer and closure info come first, then (for CLOSUREREC) the other
     functions' infix closures, and from field [envofs] the [nvars] free
     variables taken from the accumulator and the stack. CLOSUREREC pushes the
     closure; its other functions are filled in afterwards ([Rec_next]). *)
  let closure ~nvars ~envofs ~target ~pushed ~after:after_ =
    let has_vars = nvars <>:. 0 in
    let vars_sp = mux2 has_vars (sp.value -:. 1) sp.value in
    let sp_after = vars_sp +: nvars in
    let block = heap.value in
    let value = pointer (block +:. 1) in
    let final_sp = if pushed then sp_after -:. 1 else sp_after in
    [ when_ has_vars (write (sp.value -:. 1) accu.value) ]
    @ sequence
        ~copy:(`Up, vars_sp, block +:. 1 +: envofs, nvars)
        ~writes:
          ([ block, header ~size:(envofs +: nvars) ~tag:closure_tag
           ; block +:. 1, code_pointer target
           ; block +:. 2, closinfo_of envofs
           ]
           @ if pushed then [ final_sp, value ] else [])
        after_
    @ [ accu <-- value; heap <-- block +:. 1 +: envofs +: nvars; sp <-- final_sp ]
  in
  (* Raise the exception in the accumulator: unwind to the current trap
     frame, or stop if there is none. *)
  let raise_ = [ sm.set_next Raise ] in
  let atom n = pointer (n +:. (Layout.atom_base + 1)) in
  let two_operand =
    Opcode.
      [ BEQ
      ; BNEQ
      ; BLTINT
      ; BLEINT
      ; BGTINT
      ; BGEINT
      ; BULTINT
      ; BUGEINT
      ; MAKEBLOCK
      ; APPTERM
      ; CLOSURE
      ; CLOSUREREC
      ; GETGLOBALFIELD
      ; C_CALLN
      ]
  in
  let execute =
    [ (* Constants *)
      List.map (consts CONST0 val_int) ~f:(fun (o, v) -> o, [ accu <-- v ] @ next 1)
    ; List.map (consts PUSHCONST0 val_int) ~f:(fun (o, v) ->
        o, push @ [ accu <-- v ] @ next 1)
    ; [ op CONSTINT, [ accu <-- val_long arg ] @ next 2
      ; op PUSHCONSTINT, push @ [ accu <-- val_long arg ] @ next 2
      ]
      (* Stack *)
    ; List.init 8 ~f:(fun n -> nth ACC0 n, [ accu <-- stk ] @ next 1)
    ; [ op PUSH, push @ next 1; op PUSHACC0, push @ next 1 ]
    ; List.init 7 ~f:(fun n -> nth PUSHACC1 n, push @ [ accu <-- stk ] @ next 1)
    ; [ op ACC, load_late (sp.value +: arg) @ [ pc <-- pc.value +:. 2 ]
      ; op PUSHACC, push @ load_late (sp.value +: arg -:. 1) @ [ pc <-- pc.value +:. 2 ]
      ; op POP, [ sp <-- sp.value +: arg ] @ next 2
      ; ( op ASSIGN
        , store_late (sp.value +: arg) accu.value
          @ [ accu <-- val_unit; pc <-- pc.value +:. 2 ] )
      ]
      (* Environment and closures *)
    ; List.init 4 ~f:(fun n ->
        nth ENVACC1 n, load (word_of env.value +:. (n + 1)) @ [ pc <-- pc.value +:. 1 ])
    ; List.init 4 ~f:(fun n ->
        ( nth PUSHENVACC1 n
        , push @ load (word_of env.value +:. (n + 1)) @ [ pc <-- pc.value +:. 1 ] ))
    ; [ op ENVACC, load_late (word_of env.value +: arg) @ [ pc <-- pc.value +:. 2 ]
      ; ( op PUSHENVACC
        , push @ load_late (word_of env.value +: arg) @ [ pc <-- pc.value +:. 2 ] )
      ; op OFFSETCLOSUREM3, [ accu <-- env.value -:. 12 ] @ next 1
      ; op OFFSETCLOSURE0, [ accu <-- env.value ] @ next 1
      ; op OFFSETCLOSURE3, [ accu <-- env.value +:. 12 ] @ next 1
      ; op OFFSETCLOSURE, [ accu <-- env.value +: sll arg 2 ] @ next 2
      ; op PUSHOFFSETCLOSUREM3, push @ [ accu <-- env.value -:. 12 ] @ next 1
      ; op PUSHOFFSETCLOSURE0, push @ [ accu <-- env.value ] @ next 1
      ; op PUSHOFFSETCLOSURE3, push @ [ accu <-- env.value +:. 12 ] @ next 1
      ; op PUSHOFFSETCLOSURE, push @ [ accu <-- env.value +: sll arg 2 ] @ next 2
      ]
      (* Function application and return *)
    ; [ ( op PUSH_RETADDR
        , let base = sp.value -:. 3 in
          sequence
            ~writes:
              [ base, code_pointer (pc.value +:. 1 +: arg)
              ; base +:. 1, env.value
              ; base +:. 2, val_long extra_args.value
              ]
            After.fetch
          @ [ sp <-- base; pc <-- pc.value +:. 2 ] )
      ; ( op APPLY
        , [ extra_args <-- arg -:. 1; jump_closure <-- accu.value; sm.set_next Jump ] )
      ; op APPLY1, apply 1
      ; op APPLY2, apply 2
      ; op APPLY3, apply 3
      ; op APPTERM1, appterm ~nargs:(of_int ~width:w 1) ~slotsize:arg
      ; op APPTERM2, appterm ~nargs:(of_int ~width:w 2) ~slotsize:arg
      ; op APPTERM3, appterm ~nargs:(of_int ~width:w 3) ~slotsize:arg
      ; ( op RETURN
        , [ sp <-- sp.value +: arg
          ; if_
              (extra_args.value <>:. 0)
              [ extra_args <-- extra_args.value -:. 1
              ; jump_closure <-- accu.value
              ; sm.set_next Jump
              ]
              [ sm.set_next Return0 ]
          ] )
      ; ( op GRAB
        , [ if_
              (extra_args.value >=: arg)
              ([ extra_args <-- extra_args.value -: arg ] @ next 2)
              (* Too few arguments: package them into a closure that will
                 RESTART at the preceding instruction, and return it. *)
              (let num_args = extra_args.value +:. 1 in
               let block = heap.value in
               allocate ~words:(num_args +:. 4)
               @@ sequence
                 ~copy:(`Up, sp.value, block +:. 4, num_args)
                 ~writes:
                   [ block, header ~size:(num_args +:. 3) ~tag:closure_tag
                   ; block +:. 1, code_pointer (pc.value -:. 1)
                   ; block +:. 2, closinfo ~delta:2
                   ; block +:. 3, env.value
                   ]
                 After.return
               @ [ accu <-- pointer (block +:. 1)
                 ; heap <-- block +:. 4 +: num_args
                 ; sp <-- sp.value +: num_args
                 ])
          ] )
      ; (* RESTART: read env's header to find how many arguments it holds. *)
        op RESTART, [ data_raddr <-- word_of env.value -:. 1; sm.set_next Restart_header ]
      ]
      (* Integer arithmetic and comparison *)
    ; [ op NEGINT, [ accu <-- of_int ~width:w 2 -: accu.value ] @ next 1
      ; op ADDINT, binop (fun a b -> a +: b -:. 1)
      ; op SUBINT, binop (fun a b -> a -: b +:. 1)
      ; ( op MULINT
        , [ mul_a <-- long_val accu.value
          ; mul_b <-- long_val stk
          ; sp <-- sp.value +:. 1
          ; pc <-- pc.value +:. 1
          ; sm.set_next Multiply1
          ] )
      ; op ANDINT, binop ( &: )
      ; op ORINT, binop ( |: )
      ; op XORINT, binop (fun a b -> a ^: b |: one w)
      ; op LSLINT, binop (fun a b -> log_shift sll (a -:. 1) (sel_bottom (long_val b) 5) +:. 1)
      ; op LSRINT, binop (fun a b -> log_shift srl a (sel_bottom (long_val b) 5) |: one w)
      ; op ASRINT, binop (fun a b -> log_shift sra a (sel_bottom (long_val b) 5) |: one w)
      ; op EQ, binop (fun a b -> val_bool (a ==: b))
      ; op NEQ, binop (fun a b -> val_bool (a <>: b))
      ; op LTINT, binop (fun a b -> val_bool (a <+ b))
      ; op LEINT, binop (fun a b -> val_bool (a <=+ b))
      ; op GTINT, binop (fun a b -> val_bool (a >+ b))
      ; op GEINT, binop (fun a b -> val_bool (a >=+ b))
      ; op ULTINT, binop (fun a b -> val_bool (a <: b))
      ; op UGEINT, binop (fun a b -> val_bool (a >=: b))
      ; op OFFSETINT, [ accu <-- accu.value +: sll arg 1 ] @ next 2
      ; op BOOLNOT, [ accu <-- accu.value ^: of_int ~width:w 2 ] @ next 1
      ; op ISINT, [ accu <-- val_bool (lsb accu.value) ] @ next 1
      ]
      (* Branches: the offset is relative to the operand's address. *)
    ; [ op BRANCH, [ pc <-- pc.value +:. 1 +: arg; sm.set_next Fetch ]
      ; ( op BRANCHIF
        , [ if_
              (accu.value <>: val_bool gnd)
              [ pc <-- pc.value +:. 1 +: arg ]
              [ pc <-- pc.value +:. 2 ]
          ; sm.set_next Fetch
          ] )
      ; ( op BRANCHIFNOT
        , [ if_
              (accu.value ==: val_bool gnd)
              [ pc <-- pc.value +:. 1 +: arg ]
              [ pc <-- pc.value +:. 2 ]
          ; sm.set_next Fetch
          ] )
      ]
      (* Globals and blocks *)
    ; [ ( op SETGLOBAL
        , store_late (word_of globals.value +: arg) accu.value
          @ [ accu <-- val_unit; pc <-- pc.value +:. 2 ] )
      ; op GETGLOBAL, load_late (word_of globals.value +: arg) @ [ pc <-- pc.value +:. 2 ]
      ; ( op PUSHGETGLOBAL
        , push @ load_late (word_of globals.value +: arg) @ [ pc <-- pc.value +:. 2 ] )
      ; op ATOM0, [ accu <-- atom (zero w) ] @ next 1
      ; op PUSHATOM0, push @ [ accu <-- atom (zero w) ] @ next 1
      ; op ATOM, [ accu <-- atom arg ] @ next 2
      ; op PUSHATOM, push @ [ accu <-- atom arg ] @ next 2
      ; ( op MAKEBLOCK1
        , allocate ~words:(of_int ~width:w 2)
            (make_block ~size:(of_int ~width:w 1) ~tag:arg ~length:2) )
      ; ( op MAKEBLOCK2
        , allocate ~words:(of_int ~width:w 3)
            (make_block ~size:(of_int ~width:w 2) ~tag:arg ~length:2) )
      ; ( op MAKEBLOCK3
        , allocate ~words:(of_int ~width:w 4)
            (make_block ~size:(of_int ~width:w 3) ~tag:arg ~length:2) )
      ; op GETFIELD0, load (word_of accu.value) @ [ pc <-- pc.value +:. 1 ]
      ; op GETFIELD1, load (word_of accu.value +:. 1) @ [ pc <-- pc.value +:. 1 ]
      ; op GETFIELD2, load (word_of accu.value +:. 2) @ [ pc <-- pc.value +:. 1 ]
      ; op GETFIELD3, load (word_of accu.value +:. 3) @ [ pc <-- pc.value +:. 1 ]
      ; op GETFIELD, load_late (word_of accu.value +: arg) @ [ pc <-- pc.value +:. 2 ]
      ; (* C primitives, renumbered by the host (see [Primitive]). *)
        ( op C_CALL1
        , [ if_ (is_boxed arg) (boxed_start arg)
            @@ elif
              (arg ==:. Primitive.id Ensure_stack_capacity)
              ([ accu <-- val_unit ] @ next 2)
            @@ elif
                 (arg ==:. Primitive.id Fresh_oo_id)
                 ([ accu <-- val_long oo_id.value; oo_id <-- oo_id.value +:. 1 ] @ next 2)
            @@ elif
                 (arg ==:. Primitive.id Set_oo_id)
                 (write (word_of accu.value +:. 1) (val_long oo_id.value)
                  @ [ oo_id <-- oo_id.value +:. 1 ]
                  @ next 2)
            @@ elif
                 (arg ==:. Primitive.id Create_bytes)
                 (* (n + 4) / 4 words; the last byte counts the padding. *)
                 (let n = long_val accu.value in
                  let words = srl (n +:. 4) 2 in
                  let pad = sll words 2 -:. 1 -: n in
                  let block = heap.value in
                  [ if_
                      (msb n |: (n >:. 0x3F_FFFF))
                      (host_call ~nargs:(of_int ~width:w 1) ~length:2)
                      (allocate
                         ~words:(words +:. 1)
                         (sequence
                            ~writes:
                              [ block, header ~size:words ~tag:(of_int ~width:w Layout.string_tag)
                              ; block +: words, sll pad 24
                              ]
                            After.fetch
                          @ [ accu <-- pointer (block +:. 1)
                            ; heap <-- block +:. 1 +: words
                            ; pc <-- pc.value +:. 2
                            ]))
                  ])
            @@ elif
                 (is_primitive arg Primitive.[ Bytes_of_string; String_of_bytes ])
                 [ data_raddr <-- word_of accu.value -:. 1; sm.set_next Copy_string ]
            @@ elif
                 (is_primitive arg Primitive.[ String_length; Bytes_length ])
                 [ data_raddr <-- word_of accu.value -:. 1; sm.set_next Prim_string_header ]
            @@ elif
                 (arg ==:. Primitive.id Bswap16)
                 (let x = long_val accu.value in
                  [ accu <-- val_long (uresize (sel_bottom x 8 @: x.:[15, 8]) w) ] @ next 2)
            @@ elif
                 (is_primitive arg Primitive.[ Int32_bswap; Int64_bswap; Nativeint_bswap ])
                 (* The box's words, then a box of the same kind. *)
                 [ bx_kind
                   <-- mux2
                         (arg ==:. Primitive.id Int64_bswap)
                         (box_kind Int64)
                         (mux2 (arg ==:. Primitive.id Int32_bswap) (box_kind Int32) (box_kind Nativeint))
                 ; data_raddr <-- word_of accu.value +:. 1
                 ; sm.set_next Swap_lo
                 ]
            @@ elif
                 (arg ==:. Primitive.id Alloc_dummy)
                 [ prim_index <-- long_val accu.value; sm.set_next Dummy_alloc ]
            @@ elif
                 (arg ==:. Primitive.id Ba_dim_1)
                 (* The length is field 3, of a bigarray or a view of one. *)
                 (load_late (word_of accu.value +:. 3) @ [ pc <-- pc.value +:. 2 ])
                 (host_call ~nargs:(of_int ~width:w 1) ~length:2)
          ] )
      ; ( op C_CALL2
        , [ if_ (is_boxed arg) (boxed_start arg)
            @@ elif
              (is_primitive arg Primitive.[ Array_get; Array_unsafe_get; Array_get_addr ])
              [ prim_index <-- long_val stk
              ; data_raddr <-- word_of accu.value -:. 1
              ; sm.set_next Prim_array_get
              ]
            @@ elif
                 (compare_kind arg <>:. 7)
                 (allocate
                    ~words:(of_int ~width:w 256)
                    [ c_v1 <-- accu.value
                    ; c_v2 <-- stk
                    ; c_kind <-- sel_bottom (compare_kind arg) 3
                    ; c_sp <--. 0
                    ; sm.set_next Cmp_item
                    ])
            @@ elif
                 (is_primitive arg Primitive.[ String_get; Bytes_get ])
                 [ prim_index <-- long_val stk
                 ; prim_store <--. 0
                 ; num_object <--. 0
                 ; data_raddr <-- word_of accu.value -:. 1
                 ; sm.set_next Prim_byte_header
                 ]
            @@ elif
                 (is_primitive
                    arg
                    Primitive.
                      [ Bytes_get16; Bytes_get32; Bytes_get64; String_get16; String_get32; String_get64 ])
                 [ prim_index <-- long_val stk
                 ; prim_store <--. 0
                 ; num_object <--. 1
                 ; num_size
                   <-- mux2
                         (is_primitive arg Primitive.[ Bytes_get16; String_get16 ])
                         (of_int ~width:2 0)
                         (mux2
                            (is_primitive arg Primitive.[ Bytes_get32; String_get32 ])
                            (of_int ~width:2 1)
                            (of_int ~width:2 2))
                 ; data_raddr <-- word_of accu.value -:. 1
                 ; sm.set_next Prim_byte_header
                 ]
            @@ elif
                 (arg ==:. Primitive.id Update_dummy)
                 (* (dummy, value): a value that is not a block is the host's. *)
                 [ c_v2 <-- stk
                 ; if_
                     (lsb stk |: msb stk)
                     (host_call ~nargs:(of_int ~width:w 2) ~length:2)
                     [ data_raddr <-- word_of accu.value -:. 1; sm.set_next Update_header ]
                 ]
            @@ elif
                 (arg ==:. Primitive.id Atomic_load_field)
                 (load_late (word_of accu.value +: long_val stk)
                  @ [ sp <-- sp.value +:. 1; pc <-- pc.value +:. 2 ])
            @@ elif
                 (is_primitive arg Primitive.[ Array_make; Make_vect ])
                 [ prim_index <-- long_val accu.value; c_v2 <-- stk; sm.set_next Make_start ]
            @@ elif
                 (is_primitive arg Primitive.[ Ba_get_1; Ba_unsafe_get_1 ])
                 [ prim_index <-- long_val stk
                 ; prim_store <--. 0
                 ; data_raddr <-- word_of accu.value
                 ; sm.set_next Ba_custom
                 ]
            @@ elif
                 (is_primitive arg Primitive.[ Ba_get16; Ba_get32; Ba_get64 ])
                 [ prim_index <-- long_val stk
                 ; prim_store <--. 0
                 ; num_object <--. 0
                 ; num_size
                   <-- mux2
                         (arg ==:. Primitive.id Ba_get16)
                         (of_int ~width:2 0)
                         (mux2 (arg ==:. Primitive.id Ba_get32) (of_int ~width:2 1) (of_int ~width:2 2))
                 ; data_raddr <-- word_of accu.value
                 ; sm.set_next Num_custom
                 ]
            @@ elif
                 (arg ==:. Primitive.id Int_compare)
                 ([ accu
                    <-- mux2
                          (accu.value <+ stk)
                          (val_int (-1))
                          (mux2 (accu.value >+ stk) (val_int 1) (val_int 0))
                  ; sp <-- sp.value +:. 1
                  ]
                  @ next 2)
                 (host_call ~nargs:(of_int ~width:w 2) ~length:2)
          ] )
      ; ( op C_CALL3
        , [ if_
              (is_primitive arg Primitive.[ Array_set; Array_unsafe_set; Array_set_addr ])
              [ prim_index <-- long_val stk
              ; data_raddr <-- word_of accu.value -:. 1
              ; sm.set_next Prim_array_set
              ]
            @@ elif
                 (arg ==:. Primitive.id Ba_create)
                 (* (kind, layout, dims) *)
                 [ c_v2 <-- stk; data_raddr <-- sp.value +:. 1; sm.set_next Ba_new_dims ]
            @@ elif
                 (arg ==:. Primitive.id Bytes_set)
                 [ prim_index <-- long_val stk
                 ; prim_store <--. 1
                 ; num_object <--. 0
                 ; data_raddr <-- word_of accu.value -:. 1
                 ; sm.set_next Prim_byte_header
                 ]
            @@ elif
                 (is_primitive arg Primitive.[ Bytes_set16; Bytes_set32; Bytes_set64 ])
                 [ prim_index <-- long_val stk
                 ; prim_store <--. 1
                 ; num_object <--. 1
                 ; num_size
                   <-- mux2
                         (arg ==:. Primitive.id Bytes_set16)
                         (of_int ~width:2 0)
                         (mux2 (arg ==:. Primitive.id Bytes_set32) (of_int ~width:2 1) (of_int ~width:2 2))
                 ; data_raddr <-- word_of accu.value -:. 1
                 ; sm.set_next Prim_byte_header
                 ]
            @@ elif
                 (is_primitive arg Primitive.[ Ba_set_1; Ba_unsafe_set_1 ])
                 [ prim_index <-- long_val stk
                 ; prim_store <--. 1
                 ; data_raddr <-- word_of accu.value
                 ; sm.set_next Ba_custom
                 ]
            @@ elif
                 (is_primitive arg Primitive.[ Ba_set16; Ba_set32; Ba_set64 ])
                 [ prim_index <-- long_val stk
                 ; prim_store <--. 1
                 ; num_object <--. 0
                 ; num_size
                   <-- mux2
                         (arg ==:. Primitive.id Ba_set16)
                         (of_int ~width:2 0)
                         (mux2 (arg ==:. Primitive.id Ba_set32) (of_int ~width:2 1) (of_int ~width:2 2))
                 ; data_raddr <-- word_of accu.value
                 ; sm.set_next Num_custom
                 ]
                 (host_call ~nargs:(of_int ~width:w 3) ~length:2)
          ] )
      ]
    ; [ ( op C_CALL4
        , [ if_
              (arg ==:. Primitive.id Hash)
              (allocate
                 ~words:(of_int ~width:w 256)
                 (* caml_hash(count, limit, seed, obj): accu, sp[0], sp[1], sp[2]. *)
                 (let limit = long_val stk in
                  [ h_num <-- long_val accu.value
                  ; h_sz
                    <-- mux2
                          ((limit <+ zero w) |: (limit >+ of_int ~width:w 256))
                          (of_int ~width:w 256)
                          limit
                  ; data_raddr <-- sp.value +:. 1
                  ; sm.set_next Hash_seed
                  ]))
            @@ elif
                 (arg ==:. Primitive.id Fill_bigstring)
                 (* (buf, off, len, byte): accu and sp[0..2]. *)
                 [ bl_src_ba <--. 0
                 ; bl_dst_ba <--. 1
                 ; bl_fill <--. 1
                 ; bl_pop <--. 3
                 ; bl_dst <-- accu.value +: long_val stk +:. 16
                 ; bl_obj <-- accu.value
                 ; data_raddr <-- sp.value +:. 1
                 ; sm.set_next Fill_len
                 ]
                 (host_call ~nargs:(of_int ~width:w 4) ~length:2)
          ] )
      ; ( op C_CALL5
        , [ if_
              (is_primitive
                 arg
                 Primitive.
                   [ Blit_string; Blit_bytes; Blit_bigstring_to_bigstring
                   ; Blit_string_to_bigstring; Blit_bigstring_to_string ])
              (* (src, srcoff, dst, dstoff, len): accu and sp[0..3]. *)
              (let src_ba =
                 is_primitive
                   arg
                   Primitive.[ Blit_bigstring_to_bigstring; Blit_bigstring_to_string ]
               in
               [ bl_src_ba <-- src_ba
               ; bl_dst_ba
                 <-- is_primitive
                       arg
                       Primitive.[ Blit_bigstring_to_bigstring; Blit_string_to_bigstring ]
               ; bl_fill <--. 0
               ; bl_pop <--. 4
               ; bl_src
                 <-- accu.value +: long_val stk +: mux2 src_ba (of_int ~width:w 16) (zero w)
               ; data_raddr <-- sp.value +:. 1
               ; sm.set_next Blit_dst
              ])
              (host_call ~nargs:(of_int ~width:w 5) ~length:2)
          ] )
      ]
      (* Mutable fields, arrays and bytes *)
    ; List.init 4 ~f:(fun n ->
        ( nth SETFIELD0 n
        , write (word_of accu.value +:. n) stk
          @ [ sp <-- sp.value +:. 1; accu <-- val_unit ]
          @ next 1 ))
    ; [ ( op SETFIELD
        , store_late (word_of accu.value +: arg) stk
          @ [ sp <-- sp.value +:. 1; accu <-- val_unit; pc <-- pc.value +:. 2 ] )
      ; ( op VECTLENGTH
        , [ data_raddr <-- word_of accu.value -:. 1
          ; pc <-- pc.value +:. 1
          ; sm.set_next Vectlength
          ] )
      ; ( op GETVECTITEM
        , load_late (word_of accu.value +: long_val stk)
          @ [ sp <-- sp.value +:. 1; pc <-- pc.value +:. 1 ] )
      ; ( op SETVECTITEM
        , [ mem_addr <-- word_of accu.value +: long_val stk
          ; data_raddr <-- sp.value +:. 1
          ; sp <-- sp.value +:. 2
          ; accu <-- val_unit
          ; pc <-- pc.value +:. 1
          ; sm.set_next Setvectitem
          ] )
      ]
    ; List.map Opcode.[ GETSTRINGCHAR; GETBYTESCHAR ] ~f:(fun o ->
        let address = accu.value +: long_val stk in
        ( op o
        , load_late (word_of address)
          @ [ byte_lane <-- sel_bottom address 2
            ; load_byte <--. 1
            ; sp <-- sp.value +:. 1
            ; pc <-- pc.value +:. 1
            ] ))
    ; [ ( op SETBYTESCHAR
        , let address = accu.value +: long_val stk in
          [ mem_addr <-- word_of address
          ; byte_lane <-- sel_bottom address 2
          ; data_raddr <-- sp.value +:. 1
          ; sp <-- sp.value +:. 2
          ; accu <-- val_unit
          ; pc <-- pc.value +:. 1
          ; sm.set_next Setbyte_value
          ] )
      ]
      (* Exceptions *)
    ; [ ( op PUSHTRAP
        , let base = sp.value -:. 4 in
          sequence
            ~writes:
              [ base, code_pointer (pc.value +:. 1 +: arg)
              ; base +:. 1, val_long trap_off.value
              ; base +:. 2, env.value
              ; base +:. 3, val_long extra_args.value
              ]
            After.fetch
          @ [ sp <-- base; trap_off <-- base -: cur_rec.value; pc <-- pc.value +:. 2 ] )
      ; ( op POPTRAP
        , [ trap_off <-- long_val stk; sp <-- sp.value +:. 4 ] @ next 1 )
      ; op RAISE, raise_
      ; op RERAISE, raise_
      ; op RAISE_NOTRACE, raise_
      ]
      (* Effects: the stack switches of runtime/interp.c, in [Perform1] ..
         [Resume6]. *)
      (* Objects: GETMETHOD indexes the method table; GETPUBMET and
         GETDYNMET look a public method's tag up in it ([Method_meths]). *)
    ; [ ( op GETMETHOD
        , [ mem_addr <-- word_of stk
          ; mem_store <--. 0
          ; load_field <--. 1
          ; field_offset <-- long_val accu.value
          ; pc <-- pc.value +:. 1
          ; sm.set_next Memory
          ] )
      ; ( op GETPUBMET
        , push
          @ [ accu <-- val_long arg
            ; data_raddr <-- word_of accu.value
            ; pc <-- pc.value +:. 3
            ; sm.set_next Method_meths
            ] )
      ; ( op GETDYNMET
        , [ data_raddr <-- word_of stk; pc <-- pc.value +:. 1; sm.set_next Method_meths ] )
      ]
    ; [ ( op PERFORM
        , [ data_raddr <-- cur_rec.value +:. Layout.record_parent; sm.set_next Perform1 ] )
      ; ( op RESUME
        , [ fx_fn <-- stk; data_raddr <-- sp.value +:. 1; sm.set_next Resume1 ] )
      ; ( op RESUMETERM
        , [ fx_fn <-- stk; fx_n <-- arg; data_raddr <-- sp.value +:. 1; sm.set_next Resume1 ]
        )
      ; ( op REPERFORMTERM
        , [ fx_cont <-- stk; fx_n <-- arg; data_raddr <-- sp.value +:. 1; sm.set_next Reperform1 ]
        )
      ]
      (* Division *)
    ; List.map Opcode.[ DIVINT, false; MODINT, true ] ~f:(fun (o, is_mod) ->
        let a = long_val accu.value in
        let b = long_val stk in
        let abs v = mux2 (msb v) (zero w -: v) v in
        ( op o
        , [ sp <-- sp.value +:. 1
          ; pc <-- pc.value +:. 1
          ; if_
              (b ==:. 0)
              (* caml_raise_zero_divide: raise the predefined
                 Division_by_zero, global slot 5. *)
              (load_late (word_of globals.value +:. 5) @ [ raise_after_load <--. 1 ])
              [ div_n <-- abs a
              ; div_d <-- abs b
              ; div_q <--. 0
              ; div_r <--. 0
              ; div_count <--. 32
              ; div_negative_q <-- (msb a ^: msb b)
              ; div_negative_r <-- msb a
              ; div_mod <--. Bool.to_int is_mod
              ; sm.set_next Divide
              ]
          ] ))
      (* Pattern matching: integers index the table directly, blocks by tag
         after the integer cases. *)
    ; [ ( op SWITCH
        , [ switch_nint <-- uresize (sel_bottom arg 16) w
          ; if_
              (lsb accu.value)
              [ switch_index <-- long_val accu.value; sm.set_next Switch_read ]
              [ data_raddr <-- word_of accu.value -:. 1; sm.set_next Switch_tag ]
          ] )
      ; op OFFSETREF
      , [ data_raddr <-- word_of accu.value
        ; field_offset <-- sll arg 1
        ; pc <-- pc.value +:. 2
        ; sm.set_next Offsetref
        ]
      ; ( op MAKEFLOATBLOCK
          (* A flat float array: element 0 from accu, the rest from the stack,
             each a boxed double. *)
        , allocate
            ~words:(sll arg 1 +:. 1)
            (write heap.value (header ~size:(sll arg 1) ~tag:(of_int ~width:w 254))
             @ [ fb_blk <-- heap.value
               ; fb_i <--. 0
               ; fb_n <-- arg
               ; fb_src <-- accu.value
               ; heap <-- heap.value +: sll arg 1 +:. 1
               ; pc <-- pc.value +:. 2
               ; sm.set_next Floatblock_element
               ]) )
      ; ( op GETFLOATFIELD
          (* Box the double at flat field n. *)
        , allocate
            ~words:(of_int ~width:w 3)
            (write heap.value (header ~size:(of_int ~width:w 2) ~tag:(of_int ~width:w Layout.double_tag))
             @ [ fb_src <-- word_of accu.value +: sll arg 1
               ; fb_blk <-- heap.value
               ; heap <-- heap.value +:. 3
               ; pc <-- pc.value +:. 2
               ; sm.set_next Getfloat_read
               ]) )
      ; ( op SETFLOATFIELD
          (* Store the boxed double on the stack into flat field n. *)
        , [ fb_blk <-- word_of accu.value +: sll arg 1
          ; fb_src <-- stk
          ; accu <-- val_unit
          ; sp <-- sp.value +:. 1
          ; pc <-- pc.value +:. 2
          ; sm.set_next Setfloat_read
          ] )
      ; op STOP, [ sm.set_next Halted ]
        (* No signals or other domains to service. *)
      ; op CHECK_SIGNALS, next 1
      ]
      (* Two-operand instructions: keep the first operand and read the second
         in [Execute2]. PUSHGETGLOBALFIELD pushes first. *)
    ; List.map two_operand ~f:(fun o ->
        op o, [ arg1 <-- arg; code_raddr <-- pc.value +:. 2; sm.set_next Execute2 ])
    ; [ ( op PUSHGETGLOBALFIELD
        , push @ [ arg1 <-- arg; code_raddr <-- pc.value +:. 2; sm.set_next Execute2 ] )
      ]
    ]
    |> List.concat
  in
  (* [Execute2]: [arg1] is the first operand, [arg] (code_q) the second. *)
  let execute2 =
    let compare_branch f =
      (* if (arg1 op Long_val(accu)) branch, relative to the second operand. *)
      [ if_
          (f arg1.value (long_val accu.value))
          [ pc <-- pc.value +:. 2 +: arg ]
          [ pc <-- pc.value +:. 3 ]
      ; sm.set_next Fetch
      ]
    in
    let get_global_field =
      [ mem_addr <-- word_of globals.value +: arg1.value
      ; mem_store <--. 0
      ; load_field <--. 1
      ; field_offset <-- arg
      ; pc <-- pc.value +:. 3
      ; sm.set_next Memory
      ]
    in
    [ op BEQ, compare_branch ( ==: )
    ; op BNEQ, compare_branch ( <>: )
    ; op BLTINT, compare_branch ( <+ )
    ; op BLEINT, compare_branch ( <=+ )
    ; op BGTINT, compare_branch ( >+ )
    ; op BGEINT, compare_branch ( >=+ )
    ; op BULTINT, compare_branch ( <: )
    ; op BUGEINT, compare_branch ( >=: )
    ; ( op MAKEBLOCK
      , allocate ~words:(arg1.value +:. 1) (make_block ~size:arg1.value ~tag:arg ~length:3) )
    ; op APPTERM, appterm ~nargs:arg1.value ~slotsize:arg
    ; ( op CLOSURE
        (* The code offset is relative to its own address, pc + 2. *)
      , allocate
          ~words:(arg1.value +:. 3)
          (closure
             ~nvars:arg1.value
             ~envofs:(of_int ~width:w 2)
             ~target:(pc.value +:. 2 +: arg)
             ~pushed:false
             ~after:After.fetch
           @ [ pc <-- pc.value +:. 3 ]) )
    ; ( op CLOSUREREC
      , [ arg2 <-- arg; code_raddr <-- pc.value +:. 3; sm.set_next Execute3 ] )
    ; op GETGLOBALFIELD, get_global_field
    ; op PUSHGETGLOBALFIELD, get_global_field
    ; (* C_CALLN nargs prim: the host reads accu and sp[0 .. nargs - 2]. *)
      op C_CALLN, host_call ~nargs:arg1.value ~length:3
    ]
  in
  (* [Execute3]: CLOSUREREC. [arg1] is nfuncs, [arg2] nvars and [arg] the
     first function's code offset. Code offsets are relative to the start of
     their table, pc + 3. *)
  let execute3 =
    let nfuncs = arg1.value in
    let envofs = sll nfuncs 1 +: nfuncs -:. 1 (* 3 * nfuncs - 1 *) in
    [ ( op CLOSUREREC
      , allocate ~words:(envofs +: arg2.value +:. 1)
        @@ closure
          ~nvars:arg2.value
          ~envofs
          ~target:(pc.value +:. 3 +: arg)
          ~pushed:true
          ~after:After.closurerec
        @ [ rec_blk <-- heap.value
          ; rec_i <--. 1
          ; rec_n <-- nfuncs
          ; rec_k <--. 3
          ; rec_table <-- pc.value +:. 3
          ; rec_envofs <-- envofs
          ; pc <-- pc.value +:. 3 +: nfuncs
          ] )
    ]
  in
  (* Start (or restart) execution at pc 0 with the given initial state. *)
  let start =
    [ pc <--. 0
    ; accu <-- val_int 0
    ; sp <-- i.init_sp
    ; heap <-- i.init_heap
    ; env <-- i.init_env
    ; extra_args <--. 0
    ; globals <-- i.init_globals
    ; unimplemented <--. 0
    ; uncaught <--. 0
    ; trap_off <--. 1
    ; cur_rec <--. Layout.main_record l
    ; cur_limit <--. main_limit
    ; fx_raise <--. 0
    ; fx_unhandled <--. 0
    ; oo_id <--. 0
    ; from_lo <--. Layout.heap_start
    ; from_hi <--. Layout.heap_start + semispace_words
    ; to_lo <--. Layout.heap_start + semispace_words
    ; to_hi <--. Layout.heap_start + (2 * semispace_words)
    ; retrying <--. 0
    ; out_of_memory <--. 0
    ; collections <--. 0
    ; host_need <--. host_reserve
    ; sm.set_next Fetch
    ]
  in
  Flat_always.compile
    [ sm.switch
        [ Idle, [ when_ i.start start ]
        ; ( Fetch
          , [ if_
                (sp.value <: cur_limit.value)
                (* Out of stack: raise Stack_overflow (global slot 8) before
                   the next instruction can write below the stack. *)
                [ mem_addr <-- word_of globals.value +:. 8
                ; mem_store <--. 0
                ; raise_after_load <--. 1
                ; sm.set_next Memory
                ]
                [ code_raddr <-- pc.value; retrying <--. 0; sm.set_next Decode ]
            ] )
          (* After a collection: run the same instruction again, without
             counting it as a new one ([at_instruction]) and remembering that
             we have just collected. *)
        ; Fetch_after_gc, [ code_raddr <-- pc.value; sm.set_next Decode ]
        ; ( Decode
          , [ opcode <-- sel_bottom code_q 8
            ; code_raddr <-- pc.value +:. 1
            ; data_raddr <-- stack_read_address (sel_bottom code_q 8)
            ; sm.set_next Execute
            ] )
        ; ( Execute
          , [ switch opcode.value execute
            ; (* Anything not in [execute] lands here: stop and report it. *)
              when_
                (List.fold execute ~init:vdd ~f:(fun acc (o, _) -> acc &: (opcode.value <>: o)))
                [ unimplemented <--. 1; sm.set_next Halted ]
            ] )
        ; Execute2, [ switch opcode.value execute2 ]
        ; Execute3, [ switch opcode.value execute3 ]
        ; ( Memory
          , [ if_
                mem_store.value
                (write mem_addr.value mem_wdata.value @ [ sm.set_next Fetch ])
                [ data_raddr <-- mem_addr.value; sm.set_next Load ]
            ] )
        ; ( Load
          , [ if_
                load_field.value
                [ (* GETGLOBALFIELD: now load the field of what we read. *)
                  mem_addr <-- word_of data_q +: field_offset.value
                ; load_field <--. 0
                ; sm.set_next Memory
                ]
                [ if_
                    load_byte.value
                    [ accu <-- val_long (uresize (mux byte_lane.value (split_lsb ~part_width:8 data_q)) w)
                    ; load_byte <--. 0
                    ]
                    [ accu <-- data_q ]
                ; if_
                    raise_after_load.value
                    [ raise_after_load <--. 0; sm.set_next Raise ]
                    [ sm.set_next Fetch ]
                ]
            ] )
        ; ( Multiply1
          , [ mul_p1 <-- sel_bottom (mul_a.value *+ mul_b.value) w; sm.set_next Multiply2 ] )
        ; Multiply2, [ mul_p2 <-- mul_p1.value; sm.set_next Multiply3 ]
        ; Multiply3, [ accu <-- val_long mul_p2.value; sm.set_next Fetch ]
        ; ( Block_fields
          , let field = blk_field.value in
            [ (* Field j comes from the accumulator (j = 0) or the stack
                 slot read in the previous cycle (j > 0). Read the slot for
                 field j + 1 now. *)
              data_raddr <-- sp.value +: field
            ; data_we <-- vdd
            ; data_waddr <-- blk.value +:. 1 +: field
            ; data_wdata <-- mux2 (field ==:. 0) accu.value data_q
            ; blk_field <-- field +:. 1
            ; when_
                (field ==: blk_size.value -:. 1)
                [ accu <-- pointer (blk.value +:. 1)
                ; sp <-- sp.value +: blk_size.value -:. 1
                ; sm.set_next Fetch
                ]
            ] )
        ; ( Copy
          , let step v = mux2 copy_down.value (v -:. 1) (v +:. 1) in
            [ (* Write the word read in the previous cycle, if any. *)
              when_
                copy_pending.value
                (write copy_wr.value data_q @ [ copy_wr <-- step copy_wr.value ])
            ; if_
                (copy_left.value ==:. 0)
                [ copy_pending <--. 0; sm.set_next Write ]
                [ data_raddr <-- copy_rd.value
                ; copy_rd <-- step copy_rd.value
                ; copy_left <-- copy_left.value -:. 1
                ; copy_pending <--. 1
                ]
            ] )
        ; ( Write
          , let index = wr_index.value in
            [ if_
                (index ==: wr_count.value)
                [ finish_sequence ]
                (write
                   (mux index (Array.to_list (Array.map wr_addr ~f:(fun v -> v.value))))
                   (mux index (Array.to_list (Array.map wr_val ~f:(fun v -> v.value))))
                 @ [ wr_index <-- index +:. 1
                   ; when_ (index +:. 1 ==: wr_count.value) [ finish_sequence ]
                   ])
            ] )
        ; (* pc <- Code_val(closure); env <- closure. *)
          Jump, [ data_raddr <-- word_of jump_closure.value; sm.set_next Jump_target ]
        ; ( Jump_target
          , [ pc <-- pc_of_code_pointer data_q
            ; env <-- jump_closure.value
            ; sm.set_next Fetch
            ] )
        ; (* Pop a return frame: pc, env, extra_args. *)
          ( Return0
          , [ if_
                (sp.value ==: cur_rec.value)
                (* The end of a fiber: return to the parent's handle_value. *)
                [ fx_old <-- cur_rec.value
                ; fx_kind <--. 0
                ; data_raddr <-- cur_rec.value +:. Layout.record_parent
                ; sm.set_next Fiber_parent
                ]
                [ data_raddr <-- sp.value; sm.set_next Return1 ]
            ] )
        ; ( Return1
          , [ data_raddr <-- sp.value +:. 1
            ; pc <-- pc_of_code_pointer data_q
            ; sm.set_next Return2
            ] )
        ; Return2, [ data_raddr <-- sp.value +:. 2; env <-- data_q; sm.set_next Return3 ]
        ; ( Return3
          , [ extra_args <-- long_val data_q; sp <-- sp.value +:. 3; sm.set_next Fetch ] )
        ; (* RESTART: env is a partial application holding its closure in
             field 2 and the arguments so far from field 3. Push those
             arguments back and continue with the original closure. *)
          ( Restart_header
          , [ arg1 <-- uresize (srl data_q 10) w -:. 3 (* number of arguments *)
            ; data_raddr <-- word_of env.value +:. 2
            ; sm.set_next Restart_env
            ] )
        ; ( Restart_env
          , let num_args = arg1.value in
            sequence
              ~copy:(`Up, word_of env.value +:. 3, sp.value -: num_args, num_args)
              After.fetch
            @ [ sp <-- sp.value -: num_args
              ; env <-- data_q
              ; extra_args <-- extra_args.value +: num_args
              ; pc <-- pc.value +:. 1
              ] )
        ; (* CLOSUREREC: fill in function i: an infix header at field 3i - 1,
             its code pointer and closure info, and push a pointer to it. *)
          ( Rec_next
          , [ if_
                (rec_i.value ==: rec_n.value)
                [ sm.set_next Fetch ]
                [ code_raddr <-- rec_table.value +: rec_i.value; sm.set_next Rec_entry ]
            ] )
        ; ( Rec_entry
          , let k = rec_k.value in
            let envofs = rec_envofs.value -:. 3 in
            let field = rec_blk.value +: k in
            sequence
              ~writes:
                [ field, header ~size:k ~tag:infix_tag
                ; field +:. 1, code_pointer (rec_table.value +: code_q)
                ; field +:. 2, closinfo_of envofs
                ; sp.value -:. 1, pointer (field +:. 1)
                ]
              After.closurerec
            @ [ sp <-- sp.value -:. 1
              ; rec_i <-- rec_i.value +:. 1
              ; rec_k <-- k +:. 3
              ; rec_envofs <-- envofs
              ] )
        ; ( Raise
          , [ if_
                (trap_off.value >+ zero w)
                [ if_
                    (cur_rec.value ==:. Layout.main_record l)
                    [ uncaught <--. 1; sm.set_next Halted ]
                    (* Out of a fiber: to the parent's handle_exn. *)
                    [ fx_old <-- cur_rec.value
                    ; fx_kind <--. 1
                    ; data_raddr <-- cur_rec.value +:. Layout.record_parent
                    ; sm.set_next Fiber_parent
                    ]
                ]
                [ sp <-- cur_rec.value +: trap_off.value; sm.set_next Raise0 ]
            ] )
        ; (* Pop the trap frame: pc, previous trap, env, extra_args. *)
          Raise0, [ data_raddr <-- sp.value; sm.set_next Raise1 ]
        ; ( Raise1
          , [ data_raddr <-- sp.value +:. 1
            ; pc <-- pc_of_code_pointer data_q
            ; sm.set_next Raise2
            ] )
        ; ( Raise2
          , [ data_raddr <-- sp.value +:. 2
            ; trap_off <-- long_val data_q
            ; sm.set_next Raise3
            ] )
        ; Raise3, [ data_raddr <-- sp.value +:. 3; env <-- data_q; sm.set_next Raise4 ]
        ; ( Raise4
          , [ extra_args <-- long_val data_q; sp <-- sp.value +:. 4; sm.set_next Fetch ] )
        ; (* Leave stack [fx_old] for its parent and call the handler
             [fx_kind] there: with the accumulator (a fiber's result or
             exception), or with (effect, continuation, last fiber). A
             finished fiber's slot is freed; a performing one is detached. *)
          Fiber_parent, [ fx_parent <-- word_of data_q; sm.set_next Parent0 ]
        ; ( Parent0
          , let is_effect = fx_kind.value ==:. 2 in
            write
              (fx_old.value
               +: mux2
                    is_effect
                    (of_int ~width:w Layout.record_parent)
                    (of_int ~width:w Layout.record_live))
              (uresize is_effect w)
            @ [ data_raddr <-- fx_parent.value +:. Layout.record_sp
              ; cur_rec <-- fx_parent.value
              ; cur_limit <-- limit_of fx_parent.value
              ; sm.set_next Parent1
              ] )
        ; Parent1, [ sp <-- data_q; data_raddr <-- data_q; sm.set_next Parent2 ]
        ; ( Parent2
          , [ trap_off <-- long_val data_q
            ; data_raddr <-- sp.value +:. 1
            ; sm.set_next Parent3
            ] )
        ; ( Parent3
          , let is_effect = fx_kind.value ==:. 2 in
            [ extra_args <-- long_val data_q +: mux2 is_effect (of_int ~width:w 2) (zero w)
            ; data_raddr <-- fx_old.value +: uresize fx_kind.value w
            ; sm.set_next Parent4
            ] )
        ; ( Parent4
          , [ accu <-- data_q
            ; jump_closure <-- data_q
            ; if_
                (fx_kind.value ==:. 2)
                (sequence
                   ~writes:
                     [ sp.value -:. 1, accu.value
                     ; sp.value, fx_cont.value
                     ; sp.value +:. 1, stack_handle fx_old.value
                     ]
                   After.jump
                 @ [ sp <-- sp.value -:. 1 ])
                (sequence ~writes:[ sp.value +:. 1, accu.value ] After.jump
                 @ [ sp <-- sp.value +:. 1 ])
            ] )
        ; (* PERFORM, with the parent's handle in data_q. On the main stack
             (no parent) the host raises Effect.Unhandled. Otherwise make the
             continuation, push a frame, and switch to the parent. *)
          ( Perform1
          , [ if_
                (data_q ==:. 1)
                (host_call ~nargs:(of_int ~width:w 1) ~length:1)
                (allocate
                   ~words:(of_int ~width:w 3)
                   (sequence
                      ~writes:
                        [ heap.value, header ~size:(of_int ~width:w 2) ~tag:(of_int ~width:w 245)
                        ; heap.value +:. 1, stack_handle cur_rec.value
                        ; heap.value +:. 2, stack_handle cur_rec.value
                        ; sp.value -:. 1, val_long extra_args.value
                        ]
                      After.perform
                    @ [ fx_parent <-- word_of data_q
                      ; fx_old <-- cur_rec.value
                      ; fx_kind <--. 2
                      ; fx_cont <-- pointer (heap.value +:. 1)
                      ; heap <-- heap.value +:. 3
                      ]))
            ] )
        ; ( Perform2
          , let base = sp.value -:. 4 in
            sequence
              ~writes:
                [ base +:. 2, env.value
                ; base +:. 1, code_pointer (pc.value +:. 1)
                ; base, val_long trap_off.value
                ; cur_rec.value +:. Layout.record_sp, base
                ]
              After.parent
            @ [ sp <-- base ] )
        ; (* RESUME and RESUMETERM: the stack in accu, the function, argument
             and last fiber on the stack. *)
          Resume1, [ fx_arg <-- data_q; data_raddr <-- sp.value +:. 2; sm.set_next Resume2 ]
        ; ( Resume2
          , let term = sp.value +: fx_n.value -:. 2 in
            [ fx_tail <-- data_q
            ; fx_raise <--. 0
            ; if_
                (accu.value ==:. 1)
                (* Already resumed: the host raises. *)
                (host_call ~nargs:(of_int ~width:w 1) ~length:1)
                [ if_
                    (opcode.value ==: op RESUME)
                    (write (sp.value -:. 2) (val_long trap_off.value)
                     @ sequence
                         ~writes:
                           [ sp.value -:. 1, val_int 0
                           ; sp.value, code_pointer (pc.value +:. 1)
                           ; sp.value +:. 1, env.value
                           ; sp.value +:. 2, val_long extra_args.value
                           ]
                         After.resume
                     @ [ sp <-- sp.value -:. 2 ])
                    (sequence
                       ~writes:
                         [ term, val_long trap_off.value; term +:. 1, val_long extra_args.value ]
                       After.resume
                     @ [ sp <-- term ])
                ]
            ] )
        ; ( Resume3
          , let tail = mux2 (fx_tail.value ==:. 1) accu.value fx_tail.value in
            write (word_of tail +:. Layout.record_parent) (stack_handle cur_rec.value)
            @ [ sm.set_next Resume4 ] )
        ; ( Resume4
          , let r = word_of accu.value in
            write (cur_rec.value +:. Layout.record_sp) sp.value
            @ [ cur_rec <-- r
              ; cur_limit <-- limit_of r
              ; data_raddr <-- r +:. Layout.record_sp
              ; sm.set_next Resume5
              ] )
        ; Resume5, [ sp <-- data_q; data_raddr <-- data_q; sm.set_next Resume6 ]
        ; ( Resume6
          , write sp.value fx_arg.value
            @ [ trap_off <-- long_val data_q
              ; extra_args <--. 0
              ; if_
                  fx_raise.value
                  [ accu <-- fx_arg.value; fx_raise <--. 0; sm.set_next Raise ]
                  [ accu <-- fx_fn.value; jump_closure <-- fx_fn.value; sm.set_next Jump ]
              ] )
        ; (* REPERFORMTERM: the effect in accu, the continuation and its last
             fiber on the stack. Pass it on to the parent's handler, or, with
             no parent, resume the continuation raising Effect.Unhandled. *)
          ( Reperform1
          , [ fx_tail <-- data_q
            ; data_raddr <-- cur_rec.value +:. Layout.record_parent
            ; sm.set_next Reperform2
            ] )
        ; ( Reperform2
          , let term = sp.value +: fx_n.value -:. 2 in
            [ if_
                (data_q ==:. 1)
                (* The host takes the continuation (or raises if it was
                   already taken), puts the exception at sp[0] and returns
                   the stack. *)
                ([ fx_unhandled <--. 1 ] @ host_call ~nargs:(of_int ~width:w 1) ~length:0)
                (sequence
                   ~writes:
                     [ term, val_long trap_off.value
                     ; term +:. 1, val_long extra_args.value
                     ; cur_rec.value +:. Layout.record_sp, term
                     ; word_of fx_tail.value +:. Layout.record_parent, stack_handle cur_rec.value
                     ]
                   After.reperform
                 @ [ sp <-- term
                   ; fx_parent <-- word_of data_q
                   ; fx_old <-- cur_rec.value
                   ; fx_kind <--. 2
                   ])
            ] )
        ; ( Reperform3
          , write (word_of fx_cont.value +:. 1) (stack_handle fx_old.value)
            @ [ sm.set_next Parent0 ] )
        ; (* The method table: [n; mask; method, tag; method, tag; ...],
             tags in order. Field 0 is Val_int(n), the index of the last tag. *)
          ( Method_meths
          , [ m_meths <-- word_of data_q; data_raddr <-- word_of data_q; sm.set_next Method_count ]
          )
        ; Method_count, [ m_li <--. 3; m_hi <-- data_q; sm.set_next Method_loop ]
        ; ( Method_loop
          , let mi = srl (m_li.value +: m_hi.value) 1 |: one w in
            [ if_
                (m_li.value <+ m_hi.value)
                [ m_mi <-- mi; data_raddr <-- m_meths.value +: mi; sm.set_next Method_compare ]
                [ data_raddr <-- m_meths.value +: m_li.value -:. 1; sm.set_next Method_found ]
            ] )
        ; ( Method_compare
          , [ if_
                (accu.value <+ data_q)
                [ m_hi <-- m_mi.value -:. 2 ]
                [ m_li <-- m_mi.value ]
            ; sm.set_next Method_loop
            ] )
        ; Method_found, [ accu <-- data_q; sm.set_next Fetch ]
        ; Reperform_read, [ data_raddr <-- sp.value; sm.set_next Reperform_unhandled ]
        ; ( Reperform_unhandled
          , let term = sp.value +: fx_n.value -:. 2 in
            sequence
              ~writes:[ term, val_long trap_off.value; term +:. 1, val_long extra_args.value ]
              After.resume
            @ [ fx_arg <-- data_q; fx_raise <--. 1; sp <-- term ] )
        ; ( Divide
          , let partial = sel_bottom div_r.value (w - 1) @: msb div_n.value in
            let fits = partial >=: div_d.value in
            [ div_r <-- mux2 fits (partial -: div_d.value) partial
            ; div_q <-- sel_bottom div_q.value (w - 1) @: fits
            ; div_n <-- sll div_n.value 1
            ; div_count <-- div_count.value -:. 1
            ; when_ (div_count.value ==:. 1) [ sm.set_next Divide_done ]
            ] )
        ; ( Divide_done
          , let negate_if c v = mux2 c (zero w -: v) v in
            [ accu
              <-- val_long
                    (mux2
                       div_mod.value
                       (negate_if div_negative_r.value div_r.value)
                       (negate_if div_negative_q.value div_q.value))
            ; sm.set_next Fetch
            ] )
        ; ( Switch_tag
          , [ switch_index <-- switch_nint.value +: uresize (sel_bottom data_q 8) w
            ; sm.set_next Switch_read
            ] )
        ; ( Switch_read
          , [ code_raddr <-- pc.value +:. 2 +: switch_index.value; sm.set_next Switch_entry ] )
        ; (* Offsets are relative to the start of the table, pc + 2. *)
          Switch_entry, [ pc <-- pc.value +:. 2 +: code_q; sm.set_next Fetch ]
        ; ( Offsetref
          , write (word_of accu.value) (data_q +: field_offset.value)
            @ [ accu <-- val_unit; sm.set_next Fetch ] )
        ; ( Vectlength
          , let size = uresize (srl data_q 10) w in
            let double_array = sel_bottom data_q 8 ==:. 254 in
            (* A float array's size is in words; two per double on 32-bit. *)
            [ accu <-- val_long (mux2 double_array (srl size 1) size); sm.set_next Fetch ] )
        ; Setvectitem, write mem_addr.value data_q @ [ sm.set_next Fetch ]
        ; ( Setbyte_value
          , [ byte_value <-- sel_bottom (long_val data_q) 8
            ; data_raddr <-- mem_addr.value
            ; sm.set_next Setbyte_write
            ] )
        ; ( Setbyte_write
          , let bytes = split_lsb ~part_width:8 data_q in
            let updated =
              List.mapi bytes ~f:(fun n b ->
                mux2 (byte_lane.value ==:. n) byte_value.value b)
            in
            write mem_addr.value (concat_lsb updated) @ [ sm.set_next Fetch ] )
        ; (* caml_bytes_of_string: copy the block whose header we just read. *)
          ( Copy_string
          , let size = uresize (srl data_q 10) w in
            let block = heap.value in
            allocate ~words:(size +:. 1)
            @@ sequence
                 ~copy:(`Up, word_of accu.value, block +:. 1, size)
                 ~writes:[ block, data_q ]
                 After.fetch
            @ [ accu <-- pointer (block +:. 1)
              ; heap <-- block +:. 1 +: size
              ; pc <-- pc.value +:. 2
              ] )
        ; ( Gc_start
          , [ to_free <-- to_lo.value
            ; fwd_offset <--. 0
            ; fv <-- accu.value
            ; gc_ret <--. Gc_return.accu
            ; sm.set_next Fwd_check
            ] )
        ; (* Forward [fv]: if it points into from-space, make sure its block
             has been copied to to-space, and replace [fv] by the new address. *)
          ( Fwd_check
          , let is_from_pointer =
              (sel_bottom fv.value 2 ==:. 0)
              &: ~:(msb fv.value)
              &: (word_of fv.value >=: from_lo.value)
              &: (word_of fv.value <: from_hi.value)
            in
            [ if_
                is_from_pointer
                [ data_raddr <-- word_of fv.value -:. 1; sm.set_next Fwd_header ]
                [ sm.set_next Fwd_return ]
            ] )
        ; ( Fwd_header
          , let h = data_q in
            let size = uresize (srl h 10) w in
            let tag = sel_bottom h 8 in
            let colour = h.:[9, 8] in
            [ if_
                (tag ==:. Layout.infix_tag)
                [ (* An infix pointer: go back [size] words to the start of
                     the closure, and remember the offset. *)
                  fwd_offset <-- fwd_offset.value +: sll size 2
                ; fv <-- fv.value -: sll size 2
                ; sm.set_next Fwd_reread
                ]
              @@ elif
                   (colour ==:. Layout.forwarded_colour)
                   [ data_raddr <-- word_of fv.value; sm.set_next Fwd_forwarded ]
              @@ elif
                   (to_free.value +: size +:. 1 >: to_hi.value)
                   (* More live data than a semispace holds. *)
                   [ out_of_memory <--. 1; sm.set_next Halted ]
                   [ (* Copy the block: header now, fields in [Fwd_copy]. *)
                     data_we <-- vdd
                   ; data_waddr <-- to_free.value
                   ; data_wdata <-- h
                   ; fwd_header <-- h
                   ; fwd_new <-- to_free.value
                   ; to_free <-- to_free.value +: size +:. 1
                   ; gc_rd <-- word_of fv.value
                   ; gc_wr <-- to_free.value +:. 1
                   ; gc_left <-- size
                   ; gc_pending <--. 0
                   ; sm.set_next Fwd_copy
                   ]
            ] )
        ; Fwd_reread, [ data_raddr <-- word_of fv.value -:. 1; sm.set_next Fwd_header ]
        ; ( Fwd_forwarded
          , [ fv <-- data_q +: fwd_offset.value; sm.set_next Fwd_return ] )
        ; ( Fwd_copy
          , [ when_
                gc_pending.value
                (write gc_wr.value data_q @ [ gc_wr <-- gc_wr.value +:. 1 ])
            ; if_
                (gc_left.value ==:. 0)
                [ gc_pending <--. 0; sm.set_next Fwd_mark_header ]
                [ data_raddr <-- gc_rd.value
                ; gc_rd <-- gc_rd.value +:. 1
                ; gc_left <-- gc_left.value -:. 1
                ; gc_pending <--. 1
                ]
            ] )
        ; (* Leave a forwarding address in the old block. *)
          ( Fwd_mark_header
          , write
              (word_of fv.value -:. 1)
              (fwd_header.value |: of_int ~width:w (Layout.forwarded_colour lsl 8))
            @ [ sm.set_next Fwd_mark_field ] )
        ; ( Fwd_mark_field
          , let new_value = pointer (fwd_new.value +:. 1) in
            write (word_of fv.value) new_value
            @ [ fv <-- new_value +: fwd_offset.value; sm.set_next Fwd_return ] )
        ; ( Fwd_return
          , [ fwd_offset <--. 0
            ; switch
                gc_ret.value
                [ ( of_int ~width:3 Gc_return.accu
                  , [ accu <-- fv.value
                    ; fv <-- env.value
                    ; gc_ret <--. Gc_return.env
                    ; sm.set_next Fwd_check
                    ] )
                ; ( of_int ~width:3 Gc_return.env
                  , [ env <-- fv.value
                    ; fv <-- globals.value
                    ; gc_ret <--. Gc_return.globals
                    ; sm.set_next Fwd_check
                    ] )
                ; ( of_int ~width:3 Gc_return.globals
                  , [ globals <-- fv.value; gc_slot <--. 0; sm.set_next Gc_slot ] )
                ; ( of_int ~width:3 Gc_return.stack
                  , write gc_index.value fv.value
                    @ [ gc_index <-- gc_index.value +:. 1; sm.set_next Gc_stack_read ] )
                ; ( of_int ~width:3 Gc_return.field
                  , write scan_field.value fv.value @ [ sm.set_next Scan_next_field ] )
                ]
            ] )
        ; (* Roots: every live stack, from its sp to its record's three
             handlers (slots 0 .. fiber_slots, the last being the main
             stack); then words 0 to 2: the DLS, named values and host root. *)
          ( Gc_slot
          , let r = record_of_slot gc_slot.value in
            [ if_
                (gc_slot.value ==:. l.fiber_slots + 1)
                [ gc_index <--. 0
                ; gc_end <--. Layout.host_root_word + 1
                ; sm.set_next Gc_stack_read
                ]
              @@ elif
                   (gc_slot.value ==:. l.fiber_slots + 2)
                   [ scan <-- to_lo.value; sm.set_next Scan_header ]
                   [ data_raddr <-- r +:. Layout.record_live
                   ; gc_end <-- r +:. 3
                   ; sm.set_next Gc_slot_live
                   ]
            ] )
        ; ( Gc_slot_live
          , [ if_
                (data_q ==:. 0)
                [ gc_slot <-- gc_slot.value +:. 1; sm.set_next Gc_slot ]
                [ data_raddr <-- gc_end.value -:. 3 +:. Layout.record_sp
                ; sm.set_next Gc_slot_sp
                ]
            ] )
        ; ( Gc_slot_sp
          , [ gc_index <-- mux2 (gc_end.value -:. 3 ==: cur_rec.value) sp.value data_q
            ; sm.set_next Gc_stack_read
            ] )
        ; ( Gc_stack_read
          , [ if_
                (gc_index.value ==: gc_end.value)
                [ gc_slot <-- gc_slot.value +:. 1; sm.set_next Gc_slot ]
                [ data_raddr <-- gc_index.value; sm.set_next Gc_stack_value ]
            ] )
        ; ( Gc_stack_value
          , [ fv <-- data_q; gc_ret <--. Gc_return.stack; sm.set_next Fwd_check ] )
        ; (* Cheney scan: forward the fields of every block copied so far,
             which copies more blocks, until the scan catches up. *)
          ( Scan_header
          , [ if_
                (scan.value ==: to_free.value)
                [ sm.set_next Gc_done ]
                [ data_raddr <-- scan.value; sm.set_next Scan_block ]
            ] )
        ; ( Scan_block
          , let size = uresize (srl data_q 10) w in
            let tag = sel_bottom data_q 8 in
            [ if_
                ((tag >=:. Layout.no_scan_tag) |: (size ==:. 0))
                [ scan <-- scan.value +: size +:. 1; sm.set_next Scan_header ]
                [ scan_field <-- scan.value +:. 1
                ; scan_end <-- scan.value +: size
                ; sm.set_next Scan_field_read
                ]
            ] )
        ; Scan_field_read, [ data_raddr <-- scan_field.value; sm.set_next Scan_field_value ]
        ; ( Scan_field_value
          , [ fv <-- data_q; gc_ret <--. Gc_return.field; sm.set_next Fwd_check ] )
        ; ( Scan_next_field
          , [ if_
                (scan_field.value ==: scan_end.value)
                [ scan <-- scan_end.value +:. 1; sm.set_next Scan_header ]
                [ scan_field <-- scan_field.value +:. 1; sm.set_next Scan_field_read ]
            ] )
        ; ( Gc_done
          , [ heap <-- to_free.value
            ; from_lo <-- to_lo.value
            ; from_hi <-- to_hi.value
            ; to_lo <-- from_lo.value
            ; to_hi <-- from_hi.value
            ; collections <-- collections.value +:. 1
            ; retrying <--. 1
            ; sm.set_next Fetch_after_gc
            ] )
        ; ( Host_call
          , [ if_
                i.start
                (* A new program, after the last one exited during a host
                   call (caml_sys_exit). *)
                start
              @@ elif
                   i.host_continue
                [ accu <-- i.host_result
                ; heap <-- i.host_heap
                ; sp <-- sp.value +: host_pop.value
                ; pc <-- pc.value +: host_length.value
                ; host_need <--. host_reserve
                ; if_
                    fx_unhandled.value
                    (* REPERFORMTERM: the exception is at sp[0]. (The host
                       owns the read port until we leave this state.) *)
                    [ fx_unhandled <--. 0; sm.set_next Reperform_read ]
                    [ sm.set_next Fetch ]
                ]
              @@ elif
                   i.host_raise
                   [ accu <-- i.host_result
                   ; heap <-- i.host_heap
                   ; host_need <--. host_reserve
                   ; fx_unhandled <--. 0
                   ; sm.set_next Raise
                   ]
              @@ elif
                   i.host_set_globals
                   (* caml_realloc_global: the host copied the global data
                      to a bigger block. *)
                   [ globals <-- i.host_result ]
              @@ elif
                   i.host_retry
                   (* Run the C_CALL again with more heap reserved, which
                      collects first if it doesn't fit. Not a new
                      instruction, and not a retry after a collection. *)
                   [ host_need <-- i.host_result
                   ; retrying <--. 0
                   ; sm.set_next Fetch_after_gc
                   ]
                   []
            ] )
        ; (* caml_ml_string_length: (4 * size - 1) minus the padding count in
             the block's last byte. *)
          ( Prim_string_header
          , [ prim_index <-- uresize (srl data_q 10) w; sm.set_next Prim_string_read ] )
        ; ( Prim_string_read
          , [ data_raddr <-- word_of accu.value +: prim_index.value -:. 1
            ; sm.set_next Prim_string_last
            ] )
        ; ( Prim_string_last
          , [ accu
              <-- val_long
                    (sll prim_index.value 2 -:. 1 -: uresize (sel_top data_q 8) w)
            ; pc <-- pc.value +:. 2
            ; sm.set_next Fetch
            ] )
        ; (* Boxed integers: the operands' words... *)
          ( Box_a1
          , [ a_lo <-- data_q
            ; if_
                src64
                [ data_raddr <-- word_of accu.value +:. 2; sm.set_next Box_a2 ]
                ([ a_hi <-- sext data_q ] @ box_after_a)
            ] )
        ; Box_a2, [ a_hi <-- data_q ] @ box_after_a
        ; ( Box_b1
          , [ b_lo <-- data_q
            ; if_
                kind64
                [ data_raddr <-- word_of bx_b.value +:. 2; sm.set_next Box_b2 ]
                [ b_hi <-- sext data_q; sm.set_next Box_compute ]
            ] )
        ; Box_b2, [ b_hi <-- data_q; sm.set_next Box_compute ]
        ; (* ... the operation, in 64 bits ... *)
          ( Box_compute
          , let a = a_hi.value @: a_lo.value
            and b = b_hi.value @: b_lo.value in
            let count = mux2 kind64 (sel_bottom b_lo.value 6) (zero 1 @: sel_bottom b_lo.value 5) in
            let shifted f x = log_shift f x count in
            let result =
              List.fold
                Primitive.Boxed.
                  [ Add, a +: b
                  ; Sub, a -: b
                  ; And, a &: b
                  ; Or, a |: b
                  ; Xor, a ^: b
                  ; Neg, zero 64 -: a
                  ; Shift_left, shifted sll a
                  ; Shift_right, shifted sra a
                  ; ( Shift_right_unsigned
                    , shifted srl (mux2 kind64 a (zero w @: a_lo.value)) )
                  ]
                ~init:a (* of_int and the conversions: the value itself *)
                ~f:(fun acc (o, v) -> mux2 (bx_op.value ==: box_op o) v acc)
            in
            let negative x = msb x in
            let abs x = mux2 (negative x) (zero 64 -: x) x in
            [ if_
                (op_is [ Compare ])
                ([ accu
                   <-- mux2
                         (a <+ b)
                         (val_int (-1))
                         (mux2 (a ==: b) (val_int 0) (val_int 1))
                 ; sp <-- sp.value +:. 1
                 ]
                 @ next 2)
              @@ elif (op_is [ To_int ]) ([ accu <-- val_long a_lo.value ] @ next 2)
              @@ elif
                   (op_is [ Mul ])
                   [ bx_p0 <-- a_lo.value *: b_lo.value
                   ; bx_p1 <-- sel_bottom (a_lo.value *: b_hi.value) w
                   ; bx_p2 <-- sel_bottom (a_hi.value *: b_lo.value) w
                   ; sm.set_next Box_mul
                   ]
              @@ elif
                   (op_is [ Div; Mod ])
                   [ if_
                       (b ==:. 0)
                       (* Division_by_zero: the host raises it. *)
                       (host_call ~nargs:(of_int ~width:w 2) ~length:2)
                       [ dv_n <-- abs a
                       ; dv_d <-- abs b
                       ; dv_q <--. 0
                       ; dv_r <--. 0
                       ; dv_count <--. 64
                       ; dv_negq <-- (negative a ^: negative b)
                       ; dv_negr <-- negative a
                       ; sm.set_next Box_div
                       ]
                   ]
                   [ bx_r <-- result; sm.set_next Box_result ]
            ] )
        ; ( Box_mul
          , [ bx_r
              <-- bx_p0.value +: (uresize (bx_p1.value +: bx_p2.value) 64 |> fun x -> sll x 32)
            ; sm.set_next Box_result
            ] )
        ; ( Box_div
          , (* As DIVINT, on 64-bit magnitudes. *)
            let partial = sel_bottom dv_r.value 63 @: msb dv_n.value in
            let fits = partial >=: dv_d.value in
            [ dv_r <-- mux2 fits (partial -: dv_d.value) partial
            ; dv_q <-- sel_bottom dv_q.value 63 @: fits
            ; dv_n <-- sll dv_n.value 1
            ; dv_count <-- dv_count.value -:. 1
            ; when_ (dv_count.value ==:. 1) [ sm.set_next Box_div_done ]
            ] )
        ; ( Box_div_done
          , let negate_if c v = mux2 c (zero 64 -: v) v in
            [ bx_r
              <-- mux2
                    (op_is [ Mod ])
                    (negate_if dv_negr.value dv_r.value)
                    (negate_if dv_negq.value dv_q.value)
            ; sm.set_next Box_result
            ] )
        ; (* ... and the result, boxed: [id; lo] or [id; lo; hi]. *)
          ( Box_result
          , let out_kind =
              mux2
                (op_is [ To_int32 ])
                (box_kind Int32)
                (mux2 (op_is [ To_nativeint ]) (box_kind Nativeint) bx_kind.value)
            in
            let out64 = out_kind ==: box_kind Int64 in
            let size = mux2 out64 (of_int ~width:w 3) (of_int ~width:w 2) in
            let id =
              mux out_kind
                (List.map
                   [ Layout.custom_int32; Layout.custom_int64; Layout.custom_nativeint ]
                   ~f:(of_int ~width:w))
            in
            let block = heap.value in
            allocate
              ~words:(size +:. 1)
              (sequence
                 ~writes:
                   [ block, header ~size ~tag:(of_int ~width:w Layout.custom_tag)
                   ; block +:. 1, id
                   ; block +:. 2, sel_bottom bx_r.value w
                   ; ( block +: mux2 out64 (of_int ~width:w 3) (of_int ~width:w 2)
                     , mux2 out64 (sel_top bx_r.value w) (sel_bottom bx_r.value w) )
                   ]
                 After.fetch
               @ [ accu <-- pointer (block +:. 1)
                 ; heap <-- block +:. 1 +: size
                 ; sp <-- mux2 binary (sp.value +:. 1) sp.value
                 ; pc <-- pc.value +:. 2
                 ]) )
        ; (* caml_string_get, caml_bytes_get and caml_bytes_set: the length
             from the header and the last word, then the byte access of
             GETSTRINGCHAR or SETBYTESCHAR. Out of range: the host raises. *)
          ( Prim_byte_header
          , let size = uresize (srl data_q 10) w in
            [ data_raddr <-- word_of accu.value +: size -:. 1
            ; c_s1 <-- size
            ; sm.set_next Prim_byte_last
            ] )
        ; ( Prim_byte_last
          , [ (* the length *)
              c_s2 <-- sll c_s1.value 2 -:. 1 -: uresize (sel_top data_q 8) w
            ; if_ num_object.value [ sm.set_next Num_trim ] [ sm.set_next Prim_byte_check ]
            ] )
        ; ( Num_trim
          , [ (* as [Num_length]: the last index that fits *)
              c_s2 <-- c_s2.value -: (mux num_size.value (List.map [ 2; 4; 8 ] ~f:(of_int ~width:w)))
            ; prim_ok <--. 1
            ; sm.set_next Num_check
            ] )
        ; ( Prim_byte_check
          , let address = accu.value +: prim_index.value in
            [ if_
                (prim_index.value <: c_s2.value)
                [ if_
                    prim_store.value
                    [ mem_addr <-- word_of address
                    ; byte_lane <-- sel_bottom address 2
                    ; data_raddr <-- sp.value +:. 1
                    ; sp <-- sp.value +:. 2
                    ; accu <-- val_unit
                    ; pc <-- pc.value +:. 2
                    ; sm.set_next Setbyte_value
                    ]
                    (load_late (word_of address)
                     @ [ byte_lane <-- sel_bottom address 2
                       ; load_byte <--. 1
                       ; sp <-- sp.value +:. 1
                       ; pc <-- pc.value +:. 2
                       ])
                ]
                [ if_
                    prim_store.value
                    (host_call ~nargs:(of_int ~width:w 3) ~length:2)
                    (host_call ~nargs:(of_int ~width:w 2) ~length:2)
                ]
            ] )
        ; (* caml_ba_set_1 on byte elements in C layout: check the fields
             [custom_bigarray; kind; layout; length] one a cycle, then store
             as caml_bytes_set does, past those four words. The addresses
             and the decision come from registers, not straight from the
             data RAM. *)
          ( Ba_custom
          , [ prim_ok <-- (data_q ==:. Layout.custom_bigarray)
            ; data_raddr <-- word_of accu.value +:. 1
            ; sm.set_next Ba_kind
            ] )
        ; ( Ba_kind
          , [ (* sint8 (stores only: a load would need extending), uint8 or
                 char *)
              prim_ok
              <-- (prim_ok.value
                   &: ((data_q ==:. Layout.val_int 2 &: prim_store.value)
                       |: (data_q ==:. Layout.val_int 3)
                       |: (data_q ==:. Layout.val_int 12)))
            ; data_raddr <-- word_of accu.value +:. 2
            ; sm.set_next Ba_layout
            ] )
        ; ( Ba_layout
          , [ prim_ok <-- (prim_ok.value &: (data_q ==:. Layout.val_int 0))
            ; data_raddr <-- word_of accu.value +:. 3
            ; sm.set_next Ba_length
            ] )
        ; Ba_length, [ c_s2 <-- long_val data_q; sm.set_next Ba_check ]
        ; ( Ba_check
          , [ (* An index below zero compares as a large one. *)
              if_
                (prim_ok.value &: (prim_index.value <: c_s2.value))
                [ prim_index <-- prim_index.value +:. 16
                ; c_s2 <-- c_s2.value +:. 16
                ; sm.set_next Prim_byte_check
                ]
                (host_call
                   ~nargs:(mux2 prim_store.value (of_int ~width:w 3) (of_int ~width:w 2))
                   ~length:2)
            ] )
        ; (* The byte swaps of boxed integers: read, swap, and allocate in
             [Box_result] as a unary operation. *)
          ( Swap_lo
          , [ num_lo <-- data_q
            ; if_
                (bx_kind.value ==: box_kind Int64)
                [ data_raddr <-- word_of accu.value +:. 2; sm.set_next Swap_hi ]
                [ bx_r <-- uresize (concat_lsb (List.rev (split_lsb ~part_width:8 data_q))) 64
                ; bx_op <-- box_op Neg
                ; sm.set_next Box_result
                ]
            ] )
        ; ( Swap_hi
          , [ (* all eight bytes reversed *)
              bx_r
              <-- concat_lsb
                    (List.rev (split_lsb ~part_width:8 data_q)
                     @ List.rev (split_lsb ~part_width:8 num_lo.value))
            ; bx_op <-- box_op Neg
            ; sm.set_next Box_result
            ] )
        ; (* 2, 4 and 8-byte loads and stores: the bigarray must be a plain
             one and the bytes inside it. They can start anywhere, so read
             the three words they may touch. *)
          ( Num_custom
          , [ prim_ok <-- (data_q ==:. Layout.custom_bigarray)
            ; data_raddr <-- word_of accu.value +:. 3
            ; sm.set_next Num_length
            ] )
        ; ( Num_length
          , [ (* the last index that fits *)
              c_s2 <-- long_val data_q -: (mux num_size.value (List.map [ 2; 4; 8 ] ~f:(of_int ~width:w)))
            ; sm.set_next Num_check
            ] )
        ; ( Num_check
          , let address =
              accu.value
              +: prim_index.value
              +: mux2 num_object.value (zero w) (of_int ~width:w 16)
            in
            [ if_
                (* an index below zero compares as a large one *)
                (prim_ok.value &: ~:(msb c_s2.value) &: (prim_index.value <=: c_s2.value))
                [ mem_addr <-- word_of address
                ; byte_lane <-- sel_bottom address 2
                ; data_raddr <-- word_of address
                ; sm.set_next Num_w0
                ]
                (host_call
                   ~nargs:(mux2 prim_store.value (of_int ~width:w 3) (of_int ~width:w 2))
                   ~length:2)
            ] )
        ; Num_w0, [ num_w0 <-- data_q; data_raddr <-- mem_addr.value +:. 1; sm.set_next Num_w1 ]
        ; Num_w1, [ num_w1 <-- data_q; data_raddr <-- mem_addr.value +:. 2; sm.set_next Num_w2 ]
        ; ( Num_w2
          , [ num_w2 <-- data_q
            ; if_
                prim_store.value
                [ data_raddr <-- sp.value +:. 1; sm.set_next Num_value ]
                [ sm.set_next Num_get ]
            ] )
        ; ( Num_get
          , let words = num_w2.value @: num_w1.value @: num_w0.value in
            let at_lane =
              mux byte_lane.value (List.init 4 ~f:(fun n -> words.:[(8 * n) + 63, 8 * n]))
            in
            [ if_
                (num_size.value ==:. 0)
                [ accu <-- val_long (uresize (sel_bottom at_lane 16) w)
                ; sp <-- sp.value +:. 1
                ; pc <-- pc.value +:. 2
                ; sm.set_next Fetch
                ]
                (* A box, allocated as for a binary operation, which pops
                   the index. *)
                [ bx_kind <-- mux2 (num_size.value ==:. 1) (box_kind Int32) (box_kind Int64)
                ; bx_r
                  <-- mux2 (num_size.value ==:. 1) (uresize (sel_bottom at_lane 32) 64) at_lane
                ; bx_op <-- box_op Add
                ; sm.set_next Box_result
                ]
            ] )
        ; ( Num_value
          , [ (* an int for two bytes, else a box, read next *)
              num_lo <-- long_val data_q
            ; num_hi <-- data_q
            ; if_ (num_size.value ==:. 0) [ sm.set_next Num_write0 ] [ sm.set_next Num_box ]
            ] )
        ; Num_box, [ data_raddr <-- word_of num_hi.value +:. 1; sm.set_next Num_lo ]
        ; Num_lo, [ num_lo <-- data_q; data_raddr <-- word_of num_hi.value +:. 2; sm.set_next Num_hi ]
        ; Num_hi, [ num_hi <-- data_q; sm.set_next Num_write0 ]
        ; Num_write0, write mem_addr.value (num_merged 0) @ [ sm.set_next Num_write1 ]
        ; Num_write1, write (mem_addr.value +:. 1) (num_merged 1) @ [ sm.set_next Num_write2 ]
        ; ( Num_write2
          , write (mem_addr.value +:. 2) (num_merged 2)
            @ [ accu <-- val_unit
              ; sp <-- sp.value +:. 2
              ; pc <-- pc.value +:. 2
              ; sm.set_next Fetch
              ] )
        ; (* caml_array_make: [prim_index] fields, each [c_v2]. An initial
             value that's a boxed float makes a float array: the host's. *)
          ( Make_start
          , [ if_
                (msb prim_index.value
                 |: (prim_index.value ==:. 0)
                 |: (prim_index.value >:. 0x3F_FFFF))
                (host_call ~nargs:(of_int ~width:w 2) ~length:2)
                [ prim_ok <--. 1
                ; if_
                    (* a pointer to a block: neither an int nor code *)
                    (~:(lsb c_v2.value) &: ~:(msb c_v2.value))
                    [ data_raddr <-- word_of c_v2.value -:. 1; sm.set_next Make_header ]
                    [ sm.set_next Make_alloc ]
                ]
            ] )
        ; ( Make_header
          , [ prim_ok <-- (sel_bottom data_q 8 <>:. Layout.double_tag)
            ; sm.set_next Make_alloc
            ] )
        ; ( Make_alloc
          , [ if_
                prim_ok.value
                (allocate
                   ~words:(prim_index.value +:. 1)
                   (write heap.value (header ~size:prim_index.value ~tag:(zero w))
                    @ [ blk <-- heap.value
                      ; blk_size <-- prim_index.value
                      ; blk_field <--. 0
                      ; heap <-- heap.value +: prim_index.value +:. 1
                      ; fill_pop <--. 1
                      ; sm.set_next Make_fill
                      ]))
                (host_call ~nargs:(of_int ~width:w 2) ~length:2)
            ] )
        ; ( Make_fill
          , write (blk.value +:. 1 +: blk_field.value) c_v2.value
            @ [ blk_field <-- blk_field.value +:. 1
              ; when_
                  (blk_field.value ==: blk_size.value -:. 1)
                  [ accu <-- pointer (blk.value +:. 1)
                  ; sp <-- sp.value +: uresize fill_pop.value w
                  ; pc <-- pc.value +:. 2
                  ; sm.set_next Fetch
                  ]
              ] )
        ; (* caml_alloc_dummy n: a block of [n] units for [let rec] to fill
             in. None, and absurd sizes, are the host's. *)
          ( Dummy_alloc
          , [ if_
                (msb prim_index.value
                 |: (prim_index.value ==:. 0)
                 |: (prim_index.value >:. 0x3F_FFFF))
                (host_call ~nargs:(of_int ~width:w 1) ~length:2)
                (allocate
                   ~words:(prim_index.value +:. 1)
                   (write heap.value (header ~size:prim_index.value ~tag:(zero w))
                    @ [ blk <-- heap.value
                      ; blk_size <-- prim_index.value
                      ; blk_field <--. 0
                      ; heap <-- heap.value +: prim_index.value +:. 1
                      ; c_v2 <-- val_unit
                      ; fill_pop <--. 0
                      ; sm.set_next Make_fill
                      ]))
            ] )
        ; (* caml_update_dummy: the dummy takes the value's tag and contents,
             and keeps its own size. *)
          ( Update_header
          , [ c_s1 <-- uresize (srl data_q 10) w
            ; data_raddr <-- word_of c_v2.value -:. 1
            ; sm.set_next Update_value
            ] )
        ; ( Update_value
          , let size = uresize (srl data_q 10) w in
            [ if_
                (c_s1.value ==:. 0 |: (size ==:. 0))
                (host_call ~nargs:(of_int ~width:w 2) ~length:2)
                (sequence
                   ~copy:(`Up, word_of c_v2.value, word_of accu.value, size)
                   ~writes:
                     [ ( word_of accu.value -:. 1
                       , header ~size:c_s1.value ~tag:(uresize (sel_bottom data_q 8) w) )
                     ]
                   After.fetch
                 @ [ accu <-- val_unit; sp <-- sp.value +:. 1; pc <-- pc.value +:. 2 ])
            ] )
        ; (* caml_ba_create, for one dimension of 1-byte elements (kinds
             int8_signed 2, int8_unsigned 3 and char 12), as Cstruct makes:
             the [dims] array, its header and its one field. *)
          ( Ba_new_dims
          , [ c_v1 <-- data_q; data_raddr <-- word_of data_q -:. 1; sm.set_next Ba_new_header ] )
        ; ( Ba_new_header
          , [ prim_ok
              <-- (uresize (srl data_q 10) w ==:. 1
                   &: (accu.value ==: val_int 2
                       |: (accu.value ==: val_int 3)
                       |: (accu.value ==: val_int 12)))
            ; data_raddr <-- word_of c_v1.value
            ; sm.set_next Ba_new_length
            ] )
        ; ( Ba_new_length
          , [ prim_index <-- long_val data_q; sm.set_next Ba_new_alloc ] )
        ; ( Ba_new_alloc
          , let size = srl (prim_index.value +:. 3) 2 +:. 4 in
            [ if_
                (prim_ok.value
                 &: ~:(msb prim_index.value)
                 &: (prim_index.value <=:. 0x3F_FFFF))
                (allocate
                   ~words:(size +:. 1)
                   (write
                      heap.value
                      (header ~size ~tag:(of_int ~width:w Layout.custom_tag))
                    @ [ blk <-- heap.value
                      ; blk_size <-- size
                      ; blk_field <--. 0
                      ; heap <-- heap.value +: size +:. 1
                      ; sm.set_next Ba_new_fill
                      ]))
                (host_call ~nargs:(of_int ~width:w 3) ~length:2)
            ] )
        ; ( Ba_new_fill
          , (* [custom_bigarray; kind; layout; length], then zeros *)
            let field k = blk_field.value ==:. k in
            write
              (blk.value +:. 1 +: blk_field.value)
              (mux2 (field 0) (of_int ~width:w Layout.custom_bigarray)
               @@ mux2 (field 1) accu.value
               @@ mux2 (field 2) c_v2.value
               @@ mux2 (field 3) (val_long prim_index.value) (zero w))
            @ [ blk_field <-- blk_field.value +:. 1
              ; when_
                  (blk_field.value ==: blk_size.value -:. 1)
                  [ accu <-- pointer (blk.value +:. 1)
                  ; sp <-- sp.value +:. 2
                  ; pc <-- pc.value +:. 2
                  ; sm.set_next Fetch
                  ]
              ] )
        ; (* caml_blit_string/bytes: the rest of the arguments, then a byte
             at a time: read the source word, then the destination word,
             and write it back with the byte replaced. *)
          ( Blit_dst
          , [ data_raddr <-- sp.value +:. 2
            ; bl_dst <-- data_q
            ; bl_obj <-- data_q
            ; sm.set_next Blit_dst_offset
            ] )
        ; ( Blit_dst_offset
          , [ data_raddr <-- sp.value +:. 3
            ; bl_dst
              <-- bl_dst.value +: long_val data_q
                  +: mux2 bl_dst_ba.value (of_int ~width:w 16) (zero w)
            ; sm.set_next Blit_len
            ] )
        ; ( Blit_len
          , let len = long_val data_q in
            (* Overlapping with the destination above the source: copy from
               the end, as memmove does. *)
            let down = (bl_dst.value >: bl_src.value) &: (bl_dst.value <: bl_src.value +: len) in
            [ bl_len <-- len
            ; bl_down <-- down
            ; when_
                down
                [ bl_src <-- bl_src.value +: len -:. 1; bl_dst <-- bl_dst.value +: len -:. 1 ]
            ; data_raddr <-- word_of accu.value
            ; sm.set_next Blit_check_src
            ] )
        ; ( Fill_len
          , [ bl_len <-- long_val data_q
            ; bl_down <--. 0
            ; data_raddr <-- sp.value +:. 2
            ; sm.set_next Fill_byte
            ] )
        ; ( Fill_byte
          , [ byte_value <-- sel_bottom (long_val data_q) 8
            ; data_raddr <-- word_of accu.value
            ; sm.set_next Blit_check_src
            ] )
        ; (* A bigarray operand must be a plain one: field 0 of a view says
             so, and its data is elsewhere. *)
          ( Blit_check_src
          , [ prim_ok <-- (~:(bl_src_ba.value) |: (data_q ==:. Layout.custom_bigarray))
            ; data_raddr <-- word_of bl_obj.value
            ; sm.set_next Blit_check_dst
            ] )
        ; ( Blit_check_dst
          , [ prim_ok
              <-- (prim_ok.value
                   &: (~:(bl_dst_ba.value) |: (data_q ==:. Layout.custom_bigarray)))
            ; sm.set_next Blit_go
            ] )
        ; ( Blit_go
          , [ if_
                prim_ok.value
                [ sm.set_next Blit_loop ]
                (host_call ~nargs:(bl_pop.value +:. 1) ~length:2)
            ] )
        ; ( Blit_loop
          , [ if_
                (bl_len.value ==:. 0 |: msb bl_len.value)
                ([ accu <-- val_unit; sp <-- sp.value +: bl_pop.value ] @ next 2)
                [ if_
                    bl_fill.value
                    [ data_raddr <-- word_of bl_dst.value; sm.set_next Blit_dst_word ]
                    [ data_raddr <-- word_of bl_src.value; sm.set_next Blit_src_word ]
                ]
            ] )
        ; ( Blit_src_word
          , [ byte_value <-- mux (sel_bottom bl_src.value 2) (split_lsb ~part_width:8 data_q)
            ; data_raddr <-- word_of bl_dst.value
            ; sm.set_next Blit_dst_word
            ] )
        ; ( Blit_dst_word
          , let lane = sel_bottom bl_dst.value 2 in
            let updated =
              List.mapi (split_lsb ~part_width:8 data_q) ~f:(fun n b ->
                mux2 (lane ==:. n) byte_value.value b)
            in
            let step r = mux2 bl_down.value (r -:. 1) (r +:. 1) in
            write (word_of bl_dst.value) (concat_lsb updated)
            @ [ bl_src <-- step bl_src.value
              ; bl_dst <-- step bl_dst.value
              ; bl_len <-- bl_len.value -:. 1
              ; sm.set_next Blit_loop
              ] )
        ; (* Generic array access, with the array's header in data_q. Float
             arrays (flat doubles) and out-of-range indices are left to the
             host, which boxes the float or raises Invalid_argument. *)
          ( Prim_array_get
          , let size = uresize (srl data_q 10) w in
            let fast = (sel_bottom data_q 8 <>:. 254) &: (prim_index.value <: size) in
            [ if_
                fast
                (load_late (word_of accu.value +: prim_index.value)
                 @ [ sp <-- sp.value +:. 1; pc <-- pc.value +:. 2 ])
                (host_call ~nargs:(of_int ~width:w 2) ~length:2)
            ] )
        ; ( Prim_array_set
          , let size = uresize (srl data_q 10) w in
            let fast = (sel_bottom data_q 8 <>:. 254) &: (prim_index.value <: size) in
            [ if_
                fast
                [ mem_addr <-- word_of accu.value +: prim_index.value
                ; data_raddr <-- sp.value +:. 1 (* the new value *)
                ; sm.set_next Prim_array_set_value
                ]
                (host_call ~nargs:(of_int ~width:w 3) ~length:2)
            ] )
        ; ( Prim_array_set_value
          , write mem_addr.value data_q
            @ [ accu <-- val_unit
              ; sp <-- sp.value +:. 2
              ; pc <-- pc.value +:. 2
              ; sm.set_next Fetch
              ] )
        ; (* ---- Flat float blocks ---- *)
          ( Floatblock_element
          , [ if_
                (fb_i.value ==: fb_n.value)
                [ accu <-- pointer (fb_blk.value +:. 1)
                ; sp <-- sp.value +: fb_n.value -:. 1
                ; sm.set_next Fetch
                ]
                [ data_raddr <-- word_of fb_src.value; sm.set_next Floatblock_lo ]
            ] )
        ; ( Floatblock_lo
          , write (fb_blk.value +:. 1 +: sll fb_i.value 1) data_q
            @ [ data_raddr <-- word_of fb_src.value +:. 1; sm.set_next Floatblock_hi ] )
        ; ( Floatblock_hi
          , write (fb_blk.value +:. 2 +: sll fb_i.value 1) data_q
            @ [ fb_i <-- fb_i.value +:. 1
              ; if_
                  (fb_i.value +:. 1 <: fb_n.value)
                  (* Element i + 1 is the boxed double at sp[i]. *)
                  [ data_raddr <-- sp.value +: fb_i.value; sm.set_next Floatblock_next ]
                  [ sm.set_next Floatblock_element ]
              ] )
        ; Floatblock_next, [ fb_src <-- data_q; sm.set_next Floatblock_element ]
        ; (* GETFLOATFIELD: [fb_src] is the flat field, [fb_blk] the new box. *)
          Getfloat_read, [ data_raddr <-- fb_src.value; sm.set_next Getfloat_lo ]
        ; ( Getfloat_lo
          , write (fb_blk.value +:. 1) data_q
            @ [ data_raddr <-- fb_src.value +:. 1; sm.set_next Getfloat_hi ] )
        ; ( Getfloat_hi
          , write (fb_blk.value +:. 2) data_q
            @ [ accu <-- pointer (fb_blk.value +:. 1); sm.set_next Fetch ] )
        ; (* SETFLOATFIELD: [fb_src] is the boxed double, [fb_blk] the field. *)
          Setfloat_read, [ data_raddr <-- word_of fb_src.value; sm.set_next Setfloat_lo ]
        ; ( Setfloat_lo
          , write fb_blk.value data_q
            @ [ data_raddr <-- word_of fb_src.value +:. 1; sm.set_next Setfloat_hi ] )
        ; Setfloat_hi, write (fb_blk.value +:. 1) data_q @ [ sm.set_next Fetch ]
        ; (* ---- caml_compare and friends, after runtime/compare.c ----
             [c_v1], [c_v2]: the values being compared now. The work stack
             (v1, v2, next field, size) is scratch space at [heap]. Anything
             rare restarts the whole comparison as a host call: nothing has
             changed but scratch memory. *)
          ( Cmp_item
          , let v1 = c_v1.value
            and v2 = c_v2.value in
            [ if_
                ((v1 ==: v2) &: cmp_total)
                [ sm.set_next Cmp_next ]
              @@ elif
                   (lsb v1)
                   [ if_
                       (v1 ==: v2)
                       [ sm.set_next Cmp_next ]
                     @@ elif
                          (lsb v2)
                          (cmp_result (long_val v1 -: long_val v2))
                          [ data_raddr <-- word_of v2 -:. 1; sm.set_next Cmp_long_block ]
                   ]
              @@ elif
                   (lsb v2)
                   [ data_raddr <-- word_of v1 -:. 1; sm.set_next Cmp_block_long ]
                   [ data_raddr <-- word_of v1 -:. 1; sm.set_next Cmp_header1 ]
            ] )
        ; ( Cmp_long_block
          , (* An int is less than a block, unless the block is a Forward. *)
            [ if_ (sel_bottom data_q 8 ==:. 250) cmp_fallback (cmp_result (ones w)) ] )
        ; ( Cmp_block_long
          , [ if_ (sel_bottom data_q 8 ==:. 250) cmp_fallback (cmp_result (one w)) ] )
        ; ( Cmp_header1
          , [ c_t1 <-- uresize (sel_bottom data_q 8) w
            ; c_s1 <-- uresize (srl data_q 10) w
            ; data_raddr <-- word_of c_v2.value -:. 1
            ; sm.set_next Cmp_header2
            ] )
        ; ( Cmp_header2
          , let t1 = c_t1.value in
            let t2 = uresize (sel_bottom data_q 8) w in
            let s1 = c_s1.value in
            let s2 = uresize (srl data_q 10) w in
            let norm t = mux2 (t ==:. Layout.infix_tag) (of_int ~width:w Layout.closure_tag) t in
            let is t = t1 ==:. t in
            [ c_s2 <-- s2
            ; if_
                ((t1 ==:. 250) |: (t2 ==:. 250))
                cmp_fallback
              @@ elif ((norm t1) <>: (norm t2)) (cmp_result (norm t1 -: norm t2))
              @@ elif
                   (is Layout.string_tag)
                   [ data_raddr <-- word_of c_v1.value +: s1 -:. 1
                   ; sm.set_next Cmp_string_length1
                   ]
              @@ elif
                   (is Layout.double_tag)
                   [ c_idx <--. 0; c_n <--. 1; sm.set_next Cmp_double ]
              @@ elif
                   (is 254)
                   [ if_
                       (srl s1 1 <>: srl s2 1)
                       (cmp_result (srl s1 1 -: srl s2 1))
                       [ c_idx <--. 0; c_n <-- srl s1 1; sm.set_next Cmp_double ]
                   ]
              @@ elif
                   (is Layout.custom_tag)
                   [ data_raddr <-- word_of c_v1.value; sm.set_next Cmp_custom1 ]
              @@ elif
                   (is 251 |: is Layout.closure_tag |: is Layout.infix_tag |: is 245 |: is 248)
                   (* Abstract, functional, continuation, object: the host. *)
                   cmp_fallback
              @@ elif (s1 <>: s2) (cmp_result (s1 -: s2))
              @@ elif (s1 ==:. 0) [ sm.set_next Cmp_next ]
              @@ elif
                   (s1 ==:. 1)
                   [ c_idx <--. 0; sm.set_next Cmp_descend ]
              @@ elif
                   (c_sp.value ==:. cmp_stack_entries)
                   cmp_fallback
                   (* Remember fields 1 .. size-1, carry on with field 0. *)
                   [ sm.set_next Cmp_push0 ]
            ] )
        ; Cmp_push0, write cmp_top c_v1.value @ [ sm.set_next Cmp_push1 ]
        ; Cmp_push1, write (cmp_top +:. 1) c_v2.value @ [ sm.set_next Cmp_push2 ]
        ; Cmp_push2, write (cmp_top +:. 2) (one w) @ [ sm.set_next Cmp_push3 ]
        ; ( Cmp_push3
          , write (cmp_top +:. 3) c_s1.value
            @ [ c_sp <-- c_sp.value +:. 1; c_idx <--. 0; sm.set_next Cmp_descend ] )
        ; (* Compare field [c_idx] of both. *)
          ( Cmp_descend
          , [ data_raddr <-- word_of c_v1.value +: c_idx.value; sm.set_next Cmp_field1 ] )
        ; ( Cmp_field1
          , [ c_v1 <-- data_q
            ; data_raddr <-- word_of c_v2.value +: c_idx.value
            ; sm.set_next Cmp_field2
            ] )
        ; Cmp_field2, [ c_v2 <-- data_q; sm.set_next Cmp_item ]
        ; ( Cmp_next
          , [ if_
                (c_sp.value ==:. 0)
                (cmp_result (zero w))
                [ c_top <-- cmp_top_below
                ; data_raddr <-- cmp_top_below +:. 2
                ; sm.set_next Cmp_next_index
                ]
            ] )
        ; ( Cmp_next_index
          , [ c_idx <-- data_q; data_raddr <-- c_top.value +:. 3; sm.set_next Cmp_next_size ] )
        ; ( Cmp_next_size
          , [ if_
                (c_idx.value +:. 1 ==: data_q)
                [ c_sp <-- c_sp.value -:. 1 ]
                (write (c_top.value +:. 2) (c_idx.value +:. 1))
            ; data_raddr <-- c_top.value
            ; sm.set_next Cmp_next_v1
            ] )
        ; ( Cmp_next_v1
          , [ c_v1 <-- data_q; data_raddr <-- c_top.value +:. 1; sm.set_next Cmp_next_v2 ] )
        ; Cmp_next_v2, [ c_v2 <-- data_q; sm.set_next Cmp_descend ]
        ; (* Strings: lengths, then 32-bit words byte-swapped (= memcmp), the
             last one masked to the common length, then the lengths. *)
          ( Cmp_string_length1
          , [ c_len1 <-- sll c_s1.value 2 -:. 1 -: uresize (sel_top data_q 8) w
            ; data_raddr <-- word_of c_v2.value +: c_s2.value -:. 1
            ; sm.set_next Cmp_string_length2
            ] )
        ; ( Cmp_string_length2
          , [ c_len2 <-- sll c_s2.value 2 -:. 1 -: uresize (sel_top data_q 8) w
            ; c_idx <--. 0
            ; sm.set_next Cmp_string_word
            ] )
        ; ( Cmp_string_word
          , let n = mux2 (c_len1.value <: c_len2.value) c_len1.value c_len2.value in
            [ if_
                (sll c_idx.value 2 <: n)
                [ data_raddr <-- word_of c_v1.value +: c_idx.value
                ; sm.set_next Cmp_string_w1
                ]
              @@ elif
                   (c_len1.value <>: c_len2.value)
                   (cmp_result (c_len1.value -: c_len2.value))
                   [ sm.set_next Cmp_next ]
            ] )
        ; ( Cmp_string_w1
          , [ c_w1 <-- data_q
            ; data_raddr <-- word_of c_v2.value +: c_idx.value
            ; sm.set_next Cmp_string_w2
            ] )
        ; ( Cmp_string_w2
          , let n = mux2 (c_len1.value <: c_len2.value) c_len1.value c_len2.value in
            let left = n -: sll c_idx.value 2 in
            let mask =
              mux2
                (left >=:. 4)
                (ones w)
                (mux (sel_bottom left 2) (List.map [ 0; 0xFF; 0xFFFF; 0xFF_FFFF ] ~f:(of_int ~width:w)))
            in
            let bswap v = concat_lsb (List.rev (split_lsb ~part_width:8 v)) in
            let a = bswap (c_w1.value &: mask)
            and b = bswap (data_q &: mask) in
            [ if_
                (a <>: b)
                (cmp_result (mux2 (a <: b) (ones w) (one w)))
                [ c_idx <-- c_idx.value +:. 1; sm.set_next Cmp_string_word ]
            ] )
        ; (* Doubles: element [c_idx] of [c_n] (1 for a boxed float). *)
          ( Cmp_double
          , [ if_
                (c_idx.value ==: c_n.value)
                [ sm.set_next Cmp_next ]
                [ data_raddr <-- word_of c_v1.value +: sll c_idx.value 1
                ; sm.set_next Cmp_double_lo1
                ]
            ] )
        ; ( Cmp_double_lo1
          , [ c_lo1 <-- data_q
            ; data_raddr <-- word_of c_v1.value +: sll c_idx.value 1 +:. 1
            ; sm.set_next Cmp_double_hi1
            ] )
        ; ( Cmp_double_hi1
          , [ c_hi1 <-- data_q
            ; data_raddr <-- word_of c_v2.value +: sll c_idx.value 1
            ; sm.set_next Cmp_double_lo2
            ] )
        ; ( Cmp_double_lo2
          , [ c_lo2 <-- data_q
            ; data_raddr <-- word_of c_v2.value +: sll c_idx.value 1 +:. 1
            ; sm.set_next Cmp_double_hi2
            ] )
        ; ( Cmp_double_hi2
          , let x = c_hi1.value @: c_lo1.value
            and y = data_q @: c_lo2.value in
            let nan v = (v.:[62, 52] ==:. 0x7FF) &: (sel_bottom v 52 <>:. 0) in
            let both_zero = (sel_bottom x 63 ==:. 0) &: (sel_bottom y 63 ==:. 0) in
            (* IEEE order as unsigned integers: flip negatives, set the sign
               bit of positives. *)
            let key v = mux2 (msb v) ~:v (v ^: (one 1 @: zero 63)) in
            let continue = [ c_idx <-- c_idx.value +:. 1; sm.set_next Cmp_double ] in
            [ if_
                (~:(nan x) &: ~:(nan y))
                [ if_
                    (both_zero |: (x ==: y))
                    continue
                    (cmp_result (mux2 (key x <: key y) (ones w) (one w)))
                ]
              @@ elif ~:cmp_total [ c_unordered <--. 1; sm.set_next Cmp_done ]
              @@ elif ~:(nan x) (cmp_result (one w))
              @@ elif ~:(nan y) (cmp_result (ones w))
                   continue
            ] )
        ; (* Custom blocks: only the boxed integers in hardware. *)
          ( Cmp_custom1
          , [ c_w1 <-- data_q; data_raddr <-- word_of c_v2.value; sm.set_next Cmp_custom2 ] )
        ; ( Cmp_custom2
          , let boxed id =
              (id ==:. Layout.custom_int64)
              |: (id ==:. Layout.custom_int32)
              |: (id ==:. Layout.custom_nativeint)
            in
            [ c_int64 <-- (c_w1.value ==:. Layout.custom_int64)
            ; if_
                (~:(boxed c_w1.value) |: ~:(boxed data_q))
                cmp_fallback
              @@ elif
                   (c_w1.value <>: data_q)
                   (* Different kinds: by identifier, "_i" < "_j" < "_n". *)
                   (cmp_result (mux2 (c_w1.value <: data_q) (ones w) (one w)))
                   [ data_raddr <-- word_of c_v1.value +:. 1; sm.set_next Cmp_boxed_lo1 ]
            ] )
        ; ( Cmp_boxed_lo1
          , [ c_lo1 <-- data_q
            ; data_raddr <-- word_of c_v1.value +:. 2
            ; sm.set_next Cmp_boxed_hi1
            ] )
        ; ( Cmp_boxed_hi1
          , [ c_hi1 <-- data_q
            ; data_raddr <-- word_of c_v2.value +:. 1
            ; sm.set_next Cmp_boxed_lo2
            ] )
        ; ( Cmp_boxed_lo2
          , [ c_lo2 <-- data_q
            ; data_raddr <-- word_of c_v2.value +:. 2
            ; sm.set_next Cmp_boxed_hi2
            ] )
        ; ( Cmp_boxed_hi2
          , (* Int64: hi:lo signed; Int32 and Nativeint: the low word signed. *)
            let x = mux2 c_int64.value (c_hi1.value @: c_lo1.value) (sresize c_lo1.value 64)
            and y = mux2 c_int64.value (data_q @: c_lo2.value) (sresize c_lo2.value 64) in
            [ if_
                (x ==: y)
                [ sm.set_next Cmp_next ]
                (cmp_result (mux2 (x <+ y) (ones w) (one w)))
            ] )
        ; ( Cmp_done
          , let r = c_res.value in
            let unordered = c_unordered.value in
            let negative = msb r
            and is_zero = r ==:. 0 in
            let result =
              mux
                c_kind.value
                [ (* compare *)
                  mux2 negative (val_int (-1)) (mux2 is_zero (val_int 0) (val_int 1))
                ; (* equal *) val_bool (~:unordered &: is_zero)
                ; (* notequal *) val_bool (unordered |: ~:is_zero)
                ; (* lessthan *) val_bool (~:unordered &: negative)
                ; (* lessequal *) val_bool (~:unordered &: (negative |: is_zero))
                ; (* greaterthan *) val_bool (~:unordered &: ~:negative &: ~:is_zero)
                ; (* greaterequal *) val_bool (~:unordered &: ~:negative)
                ]
            in
            [ accu <-- result; sp <-- sp.value +:. 1; pc <-- pc.value +:. 2; sm.set_next Fetch ] )
        ; (* ---- caml_hash, after runtime/hash.c ---- *)
          ( Hash_seed
          , [ h_hash <-- long_val data_q; data_raddr <-- sp.value +:. 2; sm.set_next Hash_obj ] )
        ; ( Hash_obj
          , (* queue[0] = obj; the queue lives at [heap]. *)
            write heap.value data_q @ [ h_rd <--. 0; h_wr <--. 1; sm.set_next Hash_loop ] )
        ; ( Hash_loop
          , [ if_
                ((h_rd.value <: h_wr.value) &: (h_num.value >+ zero w))
                [ data_raddr <-- heap.value +: h_rd.value
                ; h_rd <-- h_rd.value +:. 1
                ; sm.set_next Hash_value
                ]
                [ sm.set_next Hash_final1 ]
            ] )
        ; Hash_value, [ h_v <-- data_q; h_darr <--. 0; sm.set_next Hash_dispatch ]
        ; ( Hash_dispatch
          , [ if_
                (lsb h_v.value |: msb h_v.value)
                (* An integer (or a code pointer): mix the raw word. *)
                (mix h_v.value Mix_return.loop @ [ h_num <-- h_num.value -:. 1 ])
                [ data_raddr <-- word_of h_v.value -:. 1; sm.set_next Hash_header ]
            ] )
        ; ( Hash_header
          , let tag = sel_bottom data_q 8 in
            let size = uresize (srl data_q 10) w in
            let clean = data_q &: of_int ~width:w (lnot 0x300 land Layout.mask32) in
            let is t = tag ==:. t in
            [ h_size <-- size
            ; if_
                (is Layout.string_tag)
                [ data_raddr <-- word_of h_v.value +: size -:. 1
                ; sm.set_next Hash_string_last
                ]
              @@ elif
                   (is Layout.double_tag)
                   [ h_daddr <-- word_of h_v.value
                   ; data_raddr <-- word_of h_v.value
                   ; h_num <-- h_num.value -:. 1
                   ; sm.set_next Hash_double_lo
                   ]
              @@ elif
                   (is 254)
                   [ h_idx <--. 0
                   ; h_end <-- srl size 1
                   ; h_darr <--. 1
                   ; sm.set_next Hash_double_array
                   ]
              @@ elif
                   (is Layout.infix_tag)
                   (* Mix the offset, then hash the enclosing closure. *)
                   (mix (sll size 2) Mix_return.redispatch
                    @ [ h_v <-- h_v.value -: sll size 2 ])
              @@ elif
                   (is 250)
                   [ data_raddr <-- word_of h_v.value; sm.set_next Hash_forward ]
              @@ elif
                   (is 248)
                   [ data_raddr <-- word_of h_v.value +:. 1; sm.set_next Hash_object ]
              @@ elif
                   (is Layout.custom_tag)
                   [ data_raddr <-- word_of h_v.value; sm.set_next Hash_custom ]
              @@ elif (is Layout.closure_tag) (mix clean Mix_return.closinfo)
              @@ elif
                   (is 251 |: is 245)
                   (* Abstract blocks and continuations: nothing. *)
                   [ sm.set_next Hash_loop ]
                   (* Others: the header, then the fields into the queue. *)
                   (mix clean Mix_return.enqueue @ [ h_idx <--. 0 ])
            ] )
        ; Hash_forward, [ h_v <-- data_q; sm.set_next Hash_dispatch ]
        ; ( Hash_object
          , (* Oid_val: Long_val(Field(v, 1)) *)
            mix (long_val data_q) Mix_return.loop @ [ h_num <-- h_num.value -:. 1 ] )
        ; ( Hash_custom
          , let id v = data_q ==:. v in
            [ h_int64 <-- id Layout.custom_int64
            ; if_
                (id Layout.custom_int64 |: id Layout.custom_int32 |: id Layout.custom_nativeint)
                [ data_raddr <-- word_of h_v.value +:. 1; sm.set_next Hash_custom_lo ]
                [ sm.set_next Hash_loop ]
            ] )
        ; ( Hash_custom_lo
          , [ if_
                h_int64.value
                [ h_tmp <-- data_q
                ; data_raddr <-- word_of h_v.value +:. 2
                ; sm.set_next Hash_custom_hi
                ]
                (mix data_q Mix_return.loop @ [ h_num <-- h_num.value -:. 1 ])
            ] )
        ; ( Hash_custom_hi
          , (* int64_hash: hi ^ lo *)
            mix (h_tmp.value ^: data_q) Mix_return.loop @ [ h_num <-- h_num.value -:. 1 ] )
        ; ( Hash_closinfo
          , (* Start_env_closinfo, then mix fields 0 .. startenv - 1. *)
            [ h_end <-- srl (data_q &: of_int ~width:w 0xFF_FFFF) 1
            ; h_idx <--. 0
            ; sm.set_next Hash_closure_field
            ] )
        ; ( Hash_closure_field
          , [ if_
                (h_idx.value <: h_end.value)
                [ data_raddr <-- word_of h_v.value +: h_idx.value
                ; sm.set_next Hash_closure_read
                ]
                [ sm.set_next Hash_enqueue ]
            ] )
        ; ( Hash_closure_read
          , mix data_q Mix_return.closure_field
            @ [ h_num <-- h_num.value -:. 1; h_idx <-- h_idx.value +:. 1 ] )
        ; ( Hash_enqueue
          , [ if_
                ((h_idx.value <: h_size.value) &: (h_wr.value <: h_sz.value))
                [ data_raddr <-- word_of h_v.value +: h_idx.value
                ; sm.set_next Hash_enqueue_write
                ]
                [ sm.set_next Hash_loop ]
            ] )
        ; ( Hash_enqueue_write
          , write (heap.value +: h_wr.value) data_q
            @ [ h_wr <-- h_wr.value +:. 1
              ; h_idx <-- h_idx.value +:. 1
              ; sm.set_next Hash_enqueue
              ] )
        ; ( Hash_string_last
          , [ h_len <-- sll h_size.value 2 -:. 1 -: uresize (sel_top data_q 8) w
            ; h_idx <--. 0
            ; sm.set_next Hash_string_word
            ] )
        ; ( Hash_string_word
          , [ if_
                (sll h_idx.value 2 +:. 4 <=: h_len.value)
                [ data_raddr <-- word_of h_v.value +: h_idx.value
                ; sm.set_next Hash_string_read
                ]
              @@ elif
                   (sel_bottom h_len.value 2 <>:. 0)
                   [ data_raddr <-- word_of h_v.value +: h_idx.value
                   ; sm.set_next Hash_string_tail
                   ]
                   [ sm.set_next Hash_string_length ]
            ] )
        ; ( Hash_string_read
          , mix data_q Mix_return.string_word @ [ h_idx <-- h_idx.value +:. 1 ] )
        ; ( Hash_string_tail
          , (* The last 1-3 bytes, little-endian. *)
            let mask =
              mux
                (sel_bottom h_len.value 2)
                (List.map [ 0; 0xFF; 0xFFFF; 0xFF_FFFF ] ~f:(of_int ~width:w))
            in
            mix (data_q &: mask) Mix_return.string_length )
        ; ( Hash_string_length
          , [ h_hash <-- h_hash.value ^: h_len.value
            ; h_num <-- h_num.value -:. 1
            ; sm.set_next Hash_loop
            ] )
        ; ( Hash_double_lo
          , [ h_tmp <-- data_q; data_raddr <-- h_daddr.value +:. 1; sm.set_next Hash_double_hi ]
          )
        ; ( Hash_double_hi
          , (* caml_hash_mix_double: all NaNs alike, -0 as +0; low word first. *)
            let hi = data_q
            and lo = h_tmp.value in
            let nan =
              (hi &: of_int ~width:w 0x7FF0_0000 ==:. 0x7FF0_0000)
              &: (lo |: (hi &: of_int ~width:w 0xF_FFFF) <>:. 0)
            in
            let negative_zero = (hi ==:. 0x8000_0000) &: (lo ==:. 0) in
            mix (mux2 nan (one w) lo) Mix_return.double_hi
            @ [ h_tmp
                <-- mux2 nan (of_int ~width:w 0x7FF0_0000) (mux2 negative_zero (zero w) hi)
              ] )
        ; ( Hash_double_array
          , [ if_
                ((h_idx.value <: h_end.value) &: (h_num.value >+ zero w))
                [ h_daddr <-- word_of h_v.value +: sll h_idx.value 1
                ; data_raddr <-- word_of h_v.value +: sll h_idx.value 1
                ; sm.set_next Hash_double_lo
                ]
                [ sm.set_next Hash_loop ]
            ] )
        ; (* MIX(h, d), three cycles: two multiplications by constants. *)
          ( Mix1
          , [ mix_p <-- sel_bottom (mix_d.value *: of_int ~width:w 0xcc9e2d51) w
            ; sm.set_next Mix2
            ] )
        ; ( Mix2
          , [ mix_p <-- sel_bottom (rotl mix_p.value 15 *: of_int ~width:w 0x1b873593) w
            ; sm.set_next Mix3
            ] )
        ; ( Mix3
          , let t = rotl (h_hash.value ^: mix_p.value) 13 in
            [ h_hash <-- t +: sll t 2 +: of_int ~width:w 0xe6546b64
            ; switch
                mix_ret.value
                [ of_int ~width:4 Mix_return.loop, [ sm.set_next Hash_loop ]
                ; of_int ~width:4 Mix_return.redispatch, [ sm.set_next Hash_dispatch ]
                ; ( of_int ~width:4 Mix_return.closinfo
                  , [ data_raddr <-- word_of h_v.value +:. 1; sm.set_next Hash_closinfo ] )
                ; of_int ~width:4 Mix_return.closure_field, [ sm.set_next Hash_closure_field ]
                ; of_int ~width:4 Mix_return.enqueue, [ sm.set_next Hash_enqueue ]
                ; of_int ~width:4 Mix_return.string_word, [ sm.set_next Hash_string_word ]
                ; of_int ~width:4 Mix_return.string_length, [ sm.set_next Hash_string_length ]
                ; ( of_int ~width:4 Mix_return.double_hi
                  , [ mix_d <-- h_tmp.value
                    ; mix_ret <--. Mix_return.double_done
                    ; sm.set_next Mix1
                    ] )
                ; ( of_int ~width:4 Mix_return.double_done
                  , [ if_
                        h_darr.value
                        [ h_num <-- h_num.value -:. 1
                        ; h_idx <-- h_idx.value +:. 1
                        ; sm.set_next Hash_double_array
                        ]
                        [ sm.set_next Hash_loop ]
                    ] )
                ]
            ] )
        ; (* FINAL_MIX, and fold into a non-negative OCaml int. *)
          ( Hash_final1
          , let h = h_hash.value in
            [ mix_p <-- sel_bottom ((h ^: srl h 16) *: of_int ~width:w 0x85ebca6b) w
            ; sm.set_next Hash_final2
            ] )
        ; ( Hash_final2
          , let t = mix_p.value ^: srl mix_p.value 13 in
            [ mix_p <-- sel_bottom (t *: of_int ~width:w 0xc2b2ae35) w
            ; sm.set_next Hash_final3
            ] )
        ; ( Hash_final3
          , let h = mix_p.value ^: srl mix_p.value 16 in
            [ accu <-- val_long (h &: of_int ~width:w 0x3FFF_FFFF)
            ; sp <-- sp.value +:. 3
            ; pc <-- pc.value +:. 2
            ; sm.set_next Fetch
            ] )
        ; Halted, [ when_ i.start start ]

        ]
    ];
  { O.running
  ; halted = sm.is Halted
  ; unimplemented = unimplemented.value
  ; uncaught = uncaught.value
  ; out_of_memory = out_of_memory.value
  ; collections = collections.value
  ; globals = globals.value
  ; host_call = sm.is Host_call
  ; heap = heap.value
  ; host_reserved = host_need.value
  ; at_instruction = sm.is Fetch &: enable
  ; pc = pc.value
  ; accu = accu.value
  ; sp = sp.value
  ; stack_high = cur_rec.value
  ; env = env.value
  ; opcode = opcode.value
  ; code_raddr = code_raddr.value
  ; data_raddr = data_raddr.value
  ; data_we = data_we.value &: enable
  ; data_waddr = data_waddr.value
  ; data_wdata = data_wdata.value
  }
;;
