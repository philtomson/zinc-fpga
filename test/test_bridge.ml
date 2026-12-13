(* Regression tests for Ddr3_bridge read recovery.

   A fake DDR IP with a response queue (responses delivered in order)
   injects delays/drops around the bridge's read timeout (1024 cycles)
   and drain window. After a delayed primer response the bridge used
   to slip by one response: every later read returned the previous
   line. The Flush-state fix must return correct data and later reads
   must return to normal latency with one command each.

   Sequence per scenario: primer (read 1), writes to lines 5,6,7
   (verify reads 2,3,4), then three rounds of readbacks of lines
   5,6,7 (reads 5..13). [delay_read] selects which read is delayed by
   [delay_cycles] (-1 = never responds); [drop_write_line] makes the
   fake IP silently drop the first write to that line, forcing a
   verify mismatch and retry. *)
open! Base
open Hardcaml
open Zinc_fpga

module Sim = Cyclesim.With_interface (Ddr3_bridge.I) (Ddr3_bridge.O)

let run_scenario ~delay_read ~delay_cycles ~drop_write_line =
  let sim = Sim.create Ddr3_bridge.create in
  let i = Cyclesim.inputs sim and o = Cyclesim.outputs sim in
  let mem = Hashtbl.create (module Int) in
  let line_words n = Option.value (Hashtbl.find mem n) ~default:(Array.create ~len:8 0) in
  let set_line n ws = Hashtbl.set mem ~key:n ~data:ws in
  let to_bits256 ws =
    Bits.concat_lsb (Array.to_list (Array.map ws ~f:(fun w -> Bits.of_int ~width:32 w)))
  in
  let of_bits256 b =
    Array.init 8 ~f:(fun k -> Bits.to_int (Bits.select b ((32 * k) + 31) (32 * k)))
  in
  i.clear := Bits.vdd;
  i.dram_clear := Bits.vdd;
  i.clock := Bits.vdd;
  i.dram_clock := Bits.vdd;
  i.calib_done := Bits.gnd;
  i.mem_valid := Bits.gnd;
  i.mem_we := Bits.gnd;
  i.mem_addr := Bits.zero 32;
  i.mem_wdata := Bits.zero 256;
  i.cmd_ready := Bits.vdd;
  i.wr_data_rdy := Bits.vdd;
  i.rd_data_valid := Bits.gnd;
  i.rd_data := Bits.zero 256;
  Cyclesim.cycle sim;
  i.clear := Bits.gnd;
  i.dram_clear := Bits.gnd;
  (* The data bus means nothing while [rd_data_valid] is low. *)
  let junk = Bits.of_int ~width:256 0xBAD in
  let queue = ref [] in
  let reads_seen = ref 0 in
  let dropped = ref false in
  let cycle () =
    (match !queue with
     | (0, ws) :: rest ->
       i.rd_data_valid := Bits.vdd;
       i.rd_data := to_bits256 ws;
       queue := rest
     | (n, ws) :: rest ->
       i.rd_data_valid := Bits.gnd;
       i.rd_data := junk;
       queue := (n - 1, ws) :: rest
     | [] ->
       i.rd_data_valid := Bits.gnd;
       i.rd_data := junk);
    Cyclesim.cycle sim;
    if Bits.to_bool !(o.cmd_en) && Bits.to_bool !(i.cmd_ready)
    then (
      let cmd = Bits.to_int !(o.cmd) in
      let addr = Bits.to_int !(o.addr) in
      let line = addr / 8 in
      if cmd = 0
      then (
        if Bits.to_bool !(o.wr_data_en)
        then (
          if line = drop_write_line && not !dropped
          then dropped := true
          else set_line line (of_bits256 !(o.wr_data))))
      else (
        Int.incr reads_seen;
        if not (!reads_seen = delay_read && delay_cycles < 0)
        then (
          let ws = line_words line in
          let latency = if !reads_seen = delay_read then delay_cycles else 29 in
          queue := !queue @ [ (latency, ws) ])))
  in
  for _ = 1 to 10 do
    cycle ()
  done;
  i.calib_done := Bits.vdd;
  let cycles = ref 0 in
  while not (Bits.to_bool !(o.init_done)) && !cycles < 20_000_000 do
    cycle ();
    Int.incr cycles
  done;
  let init_done = Bits.to_bool !(o.init_done) in
  let do_read line =
    i.mem_valid := Bits.vdd;
    i.mem_we := Bits.gnd;
    i.mem_addr := Bits.of_int ~width:32 line;
    i.mem_wdata := Bits.zero 256;
    let result = ref None in
    let n = ref 0 in
    while Option.is_none !result && !n < 200_000 do
      cycle ();
      Int.incr n;
      if Bits.to_bool !(o.mem_ready) then i.mem_valid := Bits.gnd;
      if Bits.to_bool !(o.mem_rvalid) then result := Some (of_bits256 !(o.mem_rdata))
    done;
    i.mem_valid := Bits.gnd;
    !result, !n
  in
  let do_write line ws =
    i.mem_valid := Bits.vdd;
    i.mem_we := Bits.vdd;
    i.mem_addr := Bits.of_int ~width:32 line;
    i.mem_wdata := to_bits256 ws;
    let fin = ref false and n = ref 0 in
    while (not !fin) && !n < 200_000 do
      cycle ();
      Int.incr n;
      if Bits.to_bool !(o.mem_ready)
      then (
        fin := true;
        i.mem_valid := Bits.gnd)
    done;
    i.mem_valid := Bits.gnd;
    i.mem_we := Bits.gnd;
    cycle ();
    cycle ();
    !fin
  in
  let pat ln = Array.init 8 ~f:(fun k -> (ln * 7000) + k) in
  let bad = ref 0 in
  List.iter [ 5; 6; 7 ] ~f:(fun ln -> if not (do_write ln (pat ln)) then Int.incr bad);
  let slowest_tail = ref 0 in
  List.iteri [ 5; 6; 7; 5; 6; 7; 5; 6; 7 ] ~f:(fun k ln ->
      let c = !reads_seen in
      let r, n = do_read ln in
      (match r with
       | Some ws when Array.equal Int.equal ws (pat ln) -> ()
       | _ -> Int.incr bad);
      if k >= 6 then slowest_tail := Int.max !slowest_tail n;
      if k < 4 then Stdio.printf "  read %d: %d cycles, %d cmd\n%!" k n (!reads_seen - c);
      cycle ();
      cycle ());
  Stdio.printf "init_done=%b bad=%d slowest_tail=%d reads_seen=%d\n%!" init_done !bad
    !slowest_tail !reads_seen
;;

let%expect_test "bridge: primer response late by 1500 (drain window)" =
  run_scenario ~delay_read:1 ~delay_cycles:1500 ~drop_write_line:(-1);
  [%expect {|
      read 0: 40 cycles, 1 cmd
      read 1: 40 cycles, 1 cmd
      read 2: 40 cycles, 1 cmd
      read 3: 40 cycles, 1 cmd
    init_done=true bad=0 slowest_tail=40 reads_seen=13
    |}]
;;

let%expect_test "bridge: primer response late by 3000 (after re-issue)" =
  run_scenario ~delay_read:1 ~delay_cycles:3000 ~drop_write_line:(-1);
  [%expect {|
      read 0: 40 cycles, 1 cmd
      read 1: 40 cycles, 1 cmd
      read 2: 40 cycles, 1 cmd
      read 3: 40 cycles, 1 cmd
    init_done=true bad=0 slowest_tail=40 reads_seen=14
    |}]
;;

let%expect_test "bridge: primer response lost" =
  run_scenario ~delay_read:1 ~delay_cycles:(-1) ~drop_write_line:(-1);
  [%expect {|
      read 0: 40 cycles, 1 cmd
      read 1: 40 cycles, 1 cmd
      read 2: 40 cycles, 1 cmd
      read 3: 40 cycles, 1 cmd
    init_done=true bad=0 slowest_tail=40 reads_seen=14
    |}]
;;

let%expect_test "bridge: ordinary read late by 3000" =
  run_scenario ~delay_read:5 ~delay_cycles:3000 ~drop_write_line:(-1);
  [%expect {|
      read 0: 3011 cycles, 2 cmd
      read 1: 1084 cycles, 1 cmd
      read 2: 40 cycles, 1 cmd
      read 3: 40 cycles, 1 cmd
    init_done=true bad=0 slowest_tail=40 reads_seen=14
    |}]
;;

let%expect_test "bridge: verify mismatch after re-issue (Flush_write)" =
  run_scenario ~delay_read:2 ~delay_cycles:3000 ~drop_write_line:5;
  [%expect {|
      read 0: 40 cycles, 1 cmd
      read 1: 40 cycles, 1 cmd
      read 2: 40 cycles, 1 cmd
      read 3: 40 cycles, 1 cmd
    init_done=true bad=0 slowest_tail=40 reads_seen=15
    |}]
;;

let%expect_test "bridge: primer mismatch after re-issue (Flush_primer)" =
  run_scenario ~delay_read:1 ~delay_cycles:3000 ~drop_write_line:0;
  [%expect {|
      read 0: 40 cycles, 1 cmd
      read 1: 40 cycles, 1 cmd
      read 2: 40 cycles, 1 cmd
      read 3: 40 cycles, 1 cmd
    init_done=true bad=0 slowest_tail=40 reads_seen=15
    |}]
;;
