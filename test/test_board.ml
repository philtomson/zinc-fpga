(* The whole board in simulation: load a program over the UART, run it, and
   read the result back, using the same host-side protocol code as the real
   tool. The UART runs at 4 clocks per bit to keep the simulation short. *)

open! Base
open Hardcaml
open Zinc_fpga
open Zinc_host
module Sim = Cyclesim.With_interface (Board.I) (Board.O)

let clocks_per_bit = 4

(* The board with DDR2-style memory: tiny caches (16 lines each) in front of a
   backing memory simulated here, which answers after a few cycles. *)
module Cached_board = struct
  module I = struct
    type 'a t =
      { board : 'a Board.I.t
      ; dram : 'a Board.From_dram.t
      }
    [@@deriving hardcaml]
  end

  module O = struct
    type 'a t =
      { board : 'a Board.O.t
      ; dram : 'a Board.To_dram.t
      }
    [@@deriving hardcaml]
  end

  let create (i : _ I.t) : _ O.t =
    let board, dram =
      Board.create_with
        ~clocks_per_bit
        ~layout:Zinc_isa.Layout.bram
        ~memory:(Machine.Cached { code_index_bits = 4; data_index_bits = 4 })
        ~dram:i.dram
        i.board
    in
    { O.board; dram }
  ;;
end

module Cached_sim = Cyclesim.With_interface (Cached_board.I) (Cached_board.O)

(* The board's UART pins and a function that advances it one cycle. *)
let simulated_board ~cached =
  if not cached
  then (
    let sim = Sim.create (Board.create ~clocks_per_bit) in
    let i = Cyclesim.inputs sim
    and o = Cyclesim.outputs sim in
    i.cpu_resetn, i.uart_rx, o.uart_tx, fun () -> Cyclesim.cycle sim)
  else (
    let sim = Cached_sim.create Cached_board.create in
    let i = Cyclesim.inputs sim
    and o = Cyclesim.outputs sim in
    let backing = Hashtbl.create (module Int) in
    let get a = Option.value (Hashtbl.find backing a) ~default:0 in
    let latency = 3 in
    let state = ref `Idle in
    let to_bits v = Bits.of_int ~width:32 v in
    i.dram.csr_done := Bits.vdd;
    let cycle () =
      i.dram.mem_ready := Bits.gnd;
      i.dram.mem_rvalid := Bits.gnd;
      (match !state with
       | `Idle -> if Bits.to_bool !(o.dram.mem_valid) then state := `Accepting latency
       | `Accepting n when n > 0 -> state := `Accepting (n - 1)
       | `Accepting _ ->
         i.dram.mem_ready := Bits.vdd;
         let word = Cache.line_words * Bits.to_int !(o.dram.mem_addr) in
         if Bits.to_bool !(o.dram.mem_we)
         then (
           let d = !(o.dram.mem_wdata) in
           for n = 0 to Cache.line_words - 1 do
             Hashtbl.set
               backing
               ~key:(word + n)
               ~data:(Bits.to_int (Bits.select d ((32 * n) + 31) (32 * n)))
           done;
           state := `Idle)
         else state := `Responding (latency, word)
       | `Responding (n, word) when n > 0 -> state := `Responding (n - 1, word)
       | `Responding (_, word) ->
         i.dram.mem_rvalid := Bits.vdd;
         i.dram.mem_rdata
         := Bits.concat_lsb (List.init Cache.line_words ~f:(fun n -> to_bits (get (word + n))));
         state := `Idle);
      Cyclesim.cycle sim
    in
    i.board.cpu_resetn, i.board.uart_rx, o.board.uart_tx, cycle)
;;

(* A [Protocol.link] that bit-bangs the simulated UART. *)
let simulated_link ?(cached = false) () =
  let cpu_resetn, uart_rx, uart_tx, step = simulated_board ~cached in
  cpu_resetn := Bits.vdd;
  uart_rx := Bits.vdd;
  let received = Queue.create () in
  (* Decode the board's transmit line as the simulation runs. *)
  let rx_count = ref 0 (* cycles into the current byte, 0 = idle *) in
  let rx_byte = ref 0 in
  let cycle () =
    step ();
    let line = Bits.to_int !uart_tx in
    if !rx_count = 0
    then (if line = 0 then rx_count := 1)
    else (
      Int.incr rx_count;
      (* Sample in the middle of each data bit; the start bit began at 1. *)
      let offset = !rx_count - 1 - (clocks_per_bit / 2) in
      if offset > 0 && offset % clocks_per_bit = 0
      then (
        let bit = offset / clocks_per_bit in
        if bit <= 8 then rx_byte := !rx_byte lor (line lsl (bit - 1));
        if bit = 9
        then (
          Queue.enqueue received (Char.of_int_exn !rx_byte);
          rx_byte := 0;
          rx_count := 0)))
  in
  let send_bit b =
    uart_rx := Bits.of_bool b;
    for _ = 1 to clocks_per_bit do
      cycle ()
    done
  in
  let send s =
    String.iter s ~f:(fun c ->
      let c = Char.to_int c in
      send_bit false;
      for n = 0 to 7 do
        send_bit ((c lsr n) land 1 = 1)
      done;
      send_bit true)
  in
  let receive n =
    let budget = ref 100_000 in
    while Queue.length received < n && !budget > 0 do
      cycle ();
      Int.decr budget
    done;
    if Queue.length received < n then failwith "no reply from simulated board";
    String.init n ~f:(fun _ -> Queue.dequeue_exn received)
  in
  { Protocol.send; receive; resync = (fun () -> ()) }
;;

let%expect_test "ping" =
  let link = simulated_link () in
  Stdio.printf "%b\n" (Protocol.ping link);
  [%expect {| true |}]
;;

(* Regression test: a chunk fill in [cached_memory] must not overwrite
   words written earlier in the same host call (still queued for flush,
   so the board returns its old values for them). Broke caml_parse_engine
   on the real board (parser stack writes read back as stale zeros). *)
let%expect_test "cached_memory: chunk fill keeps pending writes" =
  let link = simulated_link () in
  let m = Protocol.cached_memory ~layout:Zinc_isa.Layout.bram link in
  m.write_word 100 0x1234;
  ignore (m.read_word 90);
  Stdio.printf "%d\n" (m.read_word 100);
  [%expect {| 4660 |}]
;;

(* A board that only answers block reads, counting them. *)
let counting_link () =
  let reads = ref 0
  and pending = ref "" in
  let send packet =
    assert (Char.equal packet.[0] 'B');
    Int.incr reads;
    let be32 n = String.init 4 ~f:(fun b -> Char.of_int_exn ((n lsr (24 - (8 * b))) land 0xFF)) in
    let get pos = String.fold (String.sub packet ~pos ~len:4) ~init:0 ~f:(fun a c -> (a lsl 8) lor Char.to_int c) in
    let address = get 1 in
    (* word [a] holds [a] *)
    pending := String.concat (List.init (get 5) ~f:(fun n -> be32 (address + n)))
  in
  let receive n =
    assert (n = String.length !pending);
    !pending
  in
  { Protocol.send; receive; resync = Fn.id }, reads
;;

let%expect_test "cached_memory: walking down costs one read a block" =
  let link, reads = counting_link () in
  let m = Protocol.cached_memory ~layout:Zinc_isa.Layout.bram link in
  let right = ref true in
  for a = 1279 downto 1024 do
    if m.read_word a <> a then right := false
  done;
  Stdio.printf "%b %d\n" !right !reads;
  [%expect {| true 4 |}]
;;

let%expect_test "lexer tables: kept between calls until a collection" =
  let memory = Hashtbl.create (module Int) in
  let reads = ref 0 in
  let m =
    { Engines.read_word =
        (fun a ->
          Int.incr reads;
          Option.value (Hashtbl.find memory a) ~default:0)
    ; write_word = (fun _ _ -> assert false)
    }
  in
  (* A 100-word block at word 1000, between two words that aren't its own. *)
  Hashtbl.set memory ~key:999 ~data:(Zinc_isa.Layout.header ~size:100 ~tag:252);
  for a = 1000 to 1100 do
    Hashtbl.set memory ~key:a ~data:a
  done;
  let block = 1000 * 4 in
  let tables = Engines.Lexer_tables.create () in
  let get i =
    reads := 0;
    let w = Engines.Lexer_tables.field tables m block i in
    Stdio.printf "word %d = %d, %d read\n" i w !reads
  in
  Engines.Lexer_tables.sync tables ~collections:0;
  get 0;
  get 23;
  get 24;
  get 99;
  (* past the end: read each time *)
  get 100;
  get 100;
  Hashtbl.set memory ~key:1000 ~data:7;
  Engines.Lexer_tables.sync tables ~collections:0;
  get 0;
  Engines.Lexer_tables.sync tables ~collections:1;
  get 0;
  [%expect {|
    word 0 = 1000, 25 read
    word 23 = 1023, 0 read
    word 24 = 1024, 64 read
    word 99 = 1099, 12 read
    word 100 = 1100, 1 read
    word 100 = 1100, 1 read
    word 0 = 1000, 0 read
    word 0 = 7, 25 read
    |}]
;;

let%expect_test "load, run and read back arith over the UART" =
  let link = simulated_link () in
  let image = Image.create (Bytecode_exe.read "programs/arith.byte") in
  Protocol.load link image;
  let status = Protocol.run link in
  Stdio.print_s [%sexp (status : Protocol.status)];
  let read_word = Protocol.peek link in
  Stdio.print_s [%sexp (Heap.global ~read_word ~globals:status.globals 12 : Heap.value)];
  [%expect {|
    ((running false) (halted true) (unimplemented false) (uncaught false)
     (out_of_memory false) (host_call false) (dram_ready false) (has_dram false)
     (opcode 143) (pc 12) (accu 1) (steps 10) (cycles 35) (collections 0)
     (globals 1040) (sp 32760) (heap 371) (host_reserved 256))
    (Block (tag 0) (fields ((Int 7))))
    |}]
;;

let%expect_test "block read returns the same words as single peeks" =
  let link = simulated_link () in
  let image = Image.create (Bytecode_exe.read "programs/arith.byte") in
  Protocol.load link image;
  let base = Zinc_isa.Layout.word_of_pointer image.globals - 1 in
  let block = Protocol.peek_block link base ~count:6 in
  let single = Array.init 6 ~f:(fun n -> Protocol.peek link (base + n)) in
  Stdio.print_s [%sexp (Array.equal Int.equal block single : bool), (block : int array)];
  [%expect {| (true (13312 1096 1128 1156 1180 1216)) |}]
;;

let%expect_test "a program can start after the last one exited during a host call" =
  let link = simulated_link () in
  let exit_image = Image.create (Bytecode_exe.read "programs/exit_test.byte") in
  Protocol.load link exit_image;
  link.send Protocol.go;
  let rec until_paused () =
    let s = Protocol.status link in
    if s.host_call then s else until_paused ()
  in
  let s = until_paused () in
  Stdio.printf "first program paused in a host call: %b\n" s.host_call;
  (* The host sees caml_sys_exit and stops; the next program must still run. *)
  let image = Image.create (Bytecode_exe.read "programs/arith.byte") in
  Protocol.load link image;
  let status = Protocol.run link in
  Stdio.print_s [%sexp (status.halted : bool), (status.steps : int)];
  [%expect {|
    first program paused in a host call: true
    (true 10)
    |}]
;;

let%expect_test "reset stops an abandoned program so the next one runs" =
  let link = simulated_link () in
  (* A long-running program, started and then abandoned. *)
  Protocol.load link (Image.create (Bytecode_exe.read "programs/gcstress.byte"));
  link.send Protocol.go;
  let busy = Protocol.status link in
  Stdio.printf "abandoned program running: %b\n" busy.running;
  link.send Protocol.reset_core;
  let image = Image.create (Bytecode_exe.read "programs/arith.byte") in
  Protocol.load link image;
  let status = Protocol.run link in
  Stdio.print_s [%sexp (status.halted : bool), (status.steps : int)];
  [%expect {|
    abandoned program running: true
    (true 10)
    |}]
;;

let%expect_test "stack overflow raises Stack_overflow instead of corrupting memory" =
  let link = simulated_link () in
  let image = Image.create (Bytecode_exe.read "programs/overflow_test.byte") in
  Protocol.load link image;
  let status = Protocol.run link in
  let read_word = Protocol.peek link in
  Stdio.print_s
    [%sexp
      (status.halted : bool)
    , (status.uncaught : bool)
    , (Heap.global ~read_word ~globals:status.globals 12 : Heap.value)];
  [%expect {|
    (true false
     (Block (tag 0)
      (fields ((Block (tag 247) (fields ((Code 2) (Int 2)))) (Int -1) (Int 100)))))
    |}]
;;

let%expect_test "with caches: load, run and read back over the UART" =
  (* At 4 clocks per bit a packet takes 360 cycles, far longer than a miss,
     so this mostly checks that peeks wait for misses and that loading goes
     through the caches. *)
  let link = simulated_link ~cached:true () in
  let image = Image.create (Bytecode_exe.read "programs/hello.byte") in
  Protocol.load link image;
  let base = Zinc_isa.Layout.word_of_pointer image.globals - 1 in
  let block = Protocol.peek_block link base ~count:6 in
  let expected =
    Array.init 6 ~f:(fun n ->
      List.Assoc.find image.data (base + n) ~equal:Int.equal |> Option.value ~default:(-1))
  in
  Stdio.printf "loaded data reads back: %b\n" (Array.equal Int.equal block expected);
  let image = Image.create (Bytecode_exe.read "programs/overflow_test.byte") in
  Protocol.load link image;
  let status = Protocol.run link in
  let read_word = Protocol.peek link in
  Stdio.print_s
    [%sexp
      (status.halted : bool)
    , (status.uncaught : bool)
    , (Heap.global ~read_word ~globals:status.globals 12 : Heap.value)];
  [%expect {|
    loaded data reads back: true
    (true false
     (Block (tag 0)
      (fields ((Block (tag 247) (fields ((Code 2) (Int 2)))) (Int -1) (Int 100)))))
    |}]
;;

let%expect_test "await: the status when the core stops, then the words at sp" =
  let link = simulated_link () in
  let image = Image.create (Bytecode_exe.read "programs/exit_test.byte") in
  Protocol.load link image;
  link.send (Protocol.go ^ Protocol.await_packet);
  let s, stack = Protocol.receive_await link in
  let peeked = Array.init 4 ~f:(fun n -> Protocol.peek link (s.sp + n)) in
  Stdio.print_s
    [%sexp
      (s.host_call : bool)
    , (Array.equal Int.equal stack peeked : bool)];
  [%expect {| (true true) |}]
;;
