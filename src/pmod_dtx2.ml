(* Driver for Sipeed's PMOD-DTx2 two-digit 7-segment module, as plugged
   into the Tang Console's PMOD headers.

   Shows a byte as two hex digits (tens = high nibble, on the left). The
   digits share their segment lines, selected by [sel] (1 = tens digit),
   so they are lit alternately, each for 2^17 cycles (~381 Hz per digit
   at 50 MHz). Segments are active low; [seg] bit 0 is segment A, bit 6
   is segment G.

   The module sits rotated 180 degrees on the Console (measured: d0 read
   as P0), so the font is rotated: A<->D, B<->E, C<->F, G unchanged --
   the same remap as the reference Verilog driver in
   tang-console-138k-notes/examples/pmod_dtx2. *)

open! Base
open Hardcaml
open Signal

type t =
  { seg : Signal.t (* 7 bits: bit 0 = a ... bit 6 = g, active low *)
  ; sel : Signal.t (* 1 = tens (left) digit *)
  }

(* Segments for hex digits 0-F, bit 0 = a ... bit 6 = g, active high. *)
let font =
  [ 0x3F; 0x06; 0x5B; 0x4F; 0x66; 0x6D; 0x7D; 0x07; 0x7F; 0x6F; 0x77; 0x7C; 0x39; 0x5E
  ; 0x79; 0x71
  ]
;;

let create ?(scan_bits = 17) spec value =
  let scan = reg_fb spec ~width:scan_bits ~f:(fun c -> c +:. 1) in
  let sel = msb scan in
  let nibble = mux2 sel (sel_top value 4) (sel_bottom value 4) in
  let on = mux nibble (List.map font ~f:(of_int ~width:7)) in
  (* Rotate the font 180 degrees: {G,F,E,D,C,B,A} position i takes the
     segment opposite it in [on]. *)
  let on_rotated =
    concat_msb
      [ on.:(6); on.:(2); on.:(1); on.:(0); on.:(5); on.:(4); on.:(3) ]
  in
  { seg = ~:on_rotated; sel }
;;
