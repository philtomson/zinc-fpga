(* 8N1 UART receiver and transmitter. [clocks_per_bit] is the clock frequency
   divided by the baud rate: 868 for 115200 baud at 100 MHz.

   When that ratio isn't whole, give it as a fraction, [clocks_per_bit]
   cycles for every [per_bits] bits: 25 and 4 for 2 Mbaud at 12.5 MHz
   (6.25 cycles a bit). The counters count in [per_bits]ths of a cycle and
   carry the remainder into the next bit, so bits are 6 or 7 cycles long and
   the rate is exact on average. *)

open! Base
open Hardcaml
open Signal

module Rx = struct
  module State = struct
    type t =
      | Idle
      | Start
      | Data
      | Stop
    [@@deriving compare, enumerate, sexp_of]
  end

  type t =
    { valid : Signal.t (* high for one cycle when [data] holds a new byte *)
    ; data : Signal.t
    }

  let create ?(per_bits = 1) ~clocks_per_bit spec rx =
    let open Always in
    let counter_bits = Int.ceil_log2 (clocks_per_bit + per_bits) in
    (* The line idles high, but registers clear to 0, so keep it inverted:
       [busy_line] is 1 during a start bit or a 0 data bit. Two registers
       synchronise the asynchronous input to our clock. *)
    let busy_line = reg spec (reg spec ~:rx) in
    let sm = State_machine.create (module State) spec in
    let count = Variable.reg spec ~width:counter_bits in
    let bit = Variable.reg spec ~width:3 in
    let shift = Variable.reg spec ~width:8 in
    let valid = Variable.wire ~default:gnd in
    let expired = count.value <:. per_bits in
    let tick = count <-- count.value -:. per_bits in
    let next_bit = count <-- count.value +:. (clocks_per_bit - per_bits) in
    (* Half a bit to the middle of the start bit, less the cycle it takes to
       notice it: that cycle matters when a bit is only a few cycles. *)
    let half = Int.max 0 ((clocks_per_bit / 2) - (per_bits - 1)) in
    compile
      [ sm.switch
          [ ( Idle
            , [ when_
                  busy_line
                  [ count <--. half; sm.set_next Start ]
              ] )
          ; ( Start
            , [ tick
              ; when_
                  expired
                  [ (* Middle of the start bit: still low, or a glitch? *)
                    if_
                      busy_line
                      [ next_bit; bit <--. 0; sm.set_next Data ]
                      [ sm.set_next Idle ]
                  ]
              ] )
          ; ( Data
            , [ tick
              ; when_
                  expired
                  [ (* LSB first: shift in from the top. *)
                    shift <-- ~:busy_line @: msbs shift.value
                  ; next_bit
                  ; bit <-- bit.value +:. 1
                  ; when_ (bit.value ==:. 7) [ sm.set_next Stop ]
                  ]
              ] )
          ; ( Stop
            , [ tick
              ; when_ expired [ valid <-- vdd; sm.set_next Idle ]
              ] )
          ]
      ];
    { valid = valid.value; data = shift.value }
  ;;
end

module Tx = struct
  type t =
    { tx : Signal.t
    ; busy : Signal.t
    }

  (* [send] with [data] starts a byte if not [busy]. *)
  let create ?(per_bits = 1) ~clocks_per_bit spec ~send ~data =
    let open Always in
    let counter_bits = Int.ceil_log2 (clocks_per_bit + per_bits) in
    let count = Variable.reg spec ~width:counter_bits in
    let bits_left = Variable.reg spec ~width:4 in
    (* Start bit, 8 data bits LSB first, stop bit; stored inverted so that the
       cleared register means an idle (high) line. *)
    let shift_n = Variable.reg spec ~width:10 in
    let busy = bits_left.value <>:. 0 in
    compile
      [ if_
          busy
          [ count <-- count.value -:. per_bits
          ; when_
              (count.value <:. per_bits)
              [ count <-- count.value +:. (clocks_per_bit - per_bits)
              ; shift_n <-- srl shift_n.value 1
              ; bits_left <-- bits_left.value -:. 1
              ]
          ]
          [ when_
              send
              [ shift_n <-- ~:(vdd @: data @: gnd)
              ; count <--. clocks_per_bit - per_bits
              ; bits_left <--. 10
              ]
          ]
      ];
    { tx = ~:(lsb shift_n.value); busy }
  ;;
end
