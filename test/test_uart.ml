(* The UART with a fractional number of cycles per bit, against a line whose
   timing is independent of the clock: any phase, and a sender or receiver a
   few percent off. *)
open! Base
open Hardcaml
open Zinc_fpga

module I = struct
  type 'a t =
    { clock : 'a
    ; clear : 'a
    ; rx : 'a
    ; send : 'a
    ; data : 'a [@bits 8]
    }
  [@@deriving hardcaml]
end

module O = struct
  type 'a t =
    { valid : 'a
    ; byte : 'a [@bits 8]
    ; tx : 'a
    ; busy : 'a
    }
  [@@deriving hardcaml]
end

module Sim = Cyclesim.With_interface (I) (O)

let create_sim ~clocks_per_bit ~per_bits =
  let sim =
    Sim.create (fun (i : _ I.t) ->
      let spec = Reg_spec.create ~clock:i.clock ~clear:i.clear () in
      let rx = Uart.Rx.create ~per_bits ~clocks_per_bit spec i.rx in
      let tx = Uart.Tx.create ~per_bits ~clocks_per_bit spec ~send:i.send ~data:i.data in
      { O.valid = rx.valid; byte = rx.data; tx = tx.tx; busy = tx.busy })
  in
  let i = Cyclesim.inputs sim in
  i.rx := Bits.vdd;
  i.clear := Bits.vdd;
  Cyclesim.cycle sim;
  i.clear := Bits.gnd;
  sim
;;

let bytes = List.init 300 ~f:(fun k -> ((k * 167) + (k / 3)) % 256) @ [ 0; 255; 0x55; 0xAA ]

(* Back-to-back frames on the receive line, [error] percent off the nominal
   bit time and starting [phase] cycles after a clock edge. *)
let receive ~clocks_per_bit ~per_bits ~error ~phase =
  let sim = create_sim ~clocks_per_bit ~per_bits in
  let i = Cyclesim.inputs sim and o = Cyclesim.outputs sim in
  let bit = Float.of_int clocks_per_bit /. Float.of_int per_bits *. (1. +. (error /. 100.)) in
  let line =
    Array.of_list
      (List.concat_map bytes ~f:(fun b ->
         (0 :: List.init 8 ~f:(fun n -> (b lsr n) land 1)) @ [ 1 ]))
  in
  let got = ref [] in
  let start = 20. +. phase in
  let cycles = Int.of_float (start +. (bit *. Float.of_int (Array.length line))) + 50 in
  for cycle = 0 to cycles do
    let t = Float.of_int cycle -. start in
    let n = Int.of_float (Float.round_down (t /. bit)) in
    let level = if Float.(t < 0.) || n >= Array.length line then 1 else line.(n) in
    i.rx := Bits.of_int ~width:1 level;
    Cyclesim.cycle sim;
    if Bits.to_bool !(o.valid) then got := Bits.to_int !(o.byte) :: !got
  done;
  List.equal Int.equal (List.rev !got) bytes
;;

(* The range of sender errors, in half percent steps, that every phase
   receives correctly. *)
let tolerance ~clocks_per_bit ~per_bits =
  let good error =
    List.for_all (List.init 10 ~f:(fun p -> Float.of_int p /. 10.)) ~f:(fun phase ->
      receive ~clocks_per_bit ~per_bits ~error ~phase)
  in
  let rec reach step error = if good (error +. step) then reach step (error +. step) else error in
  if good 0.
  then Stdio.printf "%d/%d: %+.1f%% to %+.1f%%\n" clocks_per_bit per_bits (reach (-0.5) 0.) (reach 0.5 0.)
  else Stdio.printf "%d/%d: fails\n" clocks_per_bit per_bits
;;

(* The cycle of every edge the transmitter makes, against the exact times. *)
let transmit ~clocks_per_bit ~per_bits =
  let sim = create_sim ~clocks_per_bit ~per_bits in
  let i = Cyclesim.inputs sim and o = Cyclesim.outputs sim in
  let bit = Float.of_int clocks_per_bit /. Float.of_int per_bits in
  let worst = ref 0. in
  List.iter [ 0x55; 0xAA; 0x00; 0xFF; 0x8D ] ~f:(fun b ->
    i.data := Bits.of_int ~width:8 b;
    i.send := Bits.vdd;
    Cyclesim.cycle sim;
    i.send := Bits.gnd;
    let samples = ref [] in
    while Bits.to_bool !(o.busy) do
      samples := Bits.to_int !(o.tx) :: !samples;
      Cyclesim.cycle sim
    done;
    let samples = Array.of_list (List.rev !samples) in
    let expected = Array.of_list ((0 :: List.init 8 ~f:(fun n -> (b lsr n) land 1)) @ [ 1 ]) in
    Array.iteri expected ~f:(fun n level ->
      (* each bit has its level around its middle *)
      assert (samples.(Int.of_float ((Float.of_int n +. 0.5) *. bit)) = level));
    Array.iteri samples ~f:(fun c level ->
      if c > 0 && level <> samples.(c - 1)
      then (
        let off = Float.of_int c -. (Float.round_nearest (Float.of_int c /. bit) *. bit) in
        worst := Float.max !worst (Float.abs off)));
    worst := Float.max !worst (Float.abs (Float.of_int (Array.length samples) -. (10. *. bit))));
  Stdio.printf "%d/%d: edges within %.2f cycles\n" clocks_per_bit per_bits !worst
;;

let%expect_test "receive: tolerance to a sender that is off" =
  tolerance ~clocks_per_bit:25 ~per_bits:4;
  tolerance ~clocks_per_bit:25 ~per_bits:2;
  tolerance ~clocks_per_bit:25 ~per_bits:1;
  [%expect {|
    25/4: -4.0% to +6.0%
    25/2: -4.0% to +6.0%
    25/1: -4.0% to +6.5%
    |}]
;;

let%expect_test "transmit: edges at the exact bit times" =
  transmit ~clocks_per_bit:25 ~per_bits:4;
  transmit ~clocks_per_bit:25 ~per_bits:1;
  [%expect {|
    25/4: edges within 0.75 cycles
    25/1: edges within 0.00 cycles
    |}]
;;
