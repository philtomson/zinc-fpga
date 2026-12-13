(* Top level for the Sipeed Tang Retro Console (138K): the ZINC core with
   block RAM, the same UART loader protocol as the Nexys board (Board),
   one LED, and a PMOD-DTx2 two-digit display in PMOD0.

   The board's 50 MHz oscillator feeds a divide-by-4 counter whose
   output clocks the core at 12.5 MHz. That is far below the Nexys
   design's 50 MHz, but it is what the open-source flow closes timing
   at with LUT multipliers (nextpnr estimates ~22 MHz Fmax for this
   design on the GW5A-138); drop [clock_div_bits] to 1 when the
   DSP-multiplier build is available. The UART runs at 500 kbaud
   (25 core clocks per bit), so the host needs ZINC_SERIAL set to a
   500000-baud socat command. Reset is a power-on counter on the
   50 MHz clock: the registers clear to their initial values at
   configuration, and the design holds the core in reset for the
   first ~2.6 ms while supplies and the debugger reference settle.
   (Board.ml synchronises and stretches it further.)

   The display shows two-character status codes, in the convention of
   the BitNet Tang designs: E2 unimplemented opcode, E1 uncaught
   exception, E3 out of memory, A1 waiting on a host call, b1 running,
   d0 halted, and when the core is idle the low byte of the value the
   Nexys board shows on its 7-segment display (instruction count, or
   the host-set display register). The LED is dark except on a fault
   (E1/E2/E3), when it is dimmed -- at full drive it is very bright. *)

open! Base
open Hardcaml
open Signal

module I = struct
  type 'a t =
    { clock : 'a [@rtlname "clk"]
    ; uart_rx : 'a [@rtlname "uart_rx"]
    }
  [@@deriving hardcaml]
end

module O = struct
  type 'a t =
    { led : 'a [@rtlname "led"]
    ; uart_tx : 'a [@rtlname "uart_tx"] (* named from the host's side *)
    ; pmod_seg : 'a [@bits 7] [@rtlname "pmod_seg"]
    ; pmod_sel : 'a [@rtlname "pmod_sel"]
    }
  [@@deriving hardcaml]
end

(* Core clock = input clock / 2^clock_div_bits. *)
let clock_div_bits = 2

let create (i : _ I.t) : _ O.t =
  let open Always in
  let spec = Reg_spec.create ~clock:i.clock () in
  (* Power-on reset: count up to all-ones and stay there. *)
  let por_cnt = Variable.reg spec ~width:18 in
  let por_done = msb por_cnt.value in
  (* Free-running 4-bit counter for the LED dimming PWM. *)
  let pwm_cnt = Variable.reg spec ~width:4 in
  (* The core clock divider (top bit toggles every 2^div_bits cycles). *)
  let div_cnt =
    reg_fb spec ~width:clock_div_bits ~f:(fun c -> c +:. 1)
  in
  let core_clock = msb div_cnt in
  compile
    [ por_cnt <-- mux2 por_done por_cnt.value (por_cnt.value +:. 1)
    ; pwm_cnt <-- pwm_cnt.value +:. 1
    ];
  let s =
    Board.create_impl
      ~clocks_per_bit:25 (* core clock / 25 = 500 kbaud at 12.5 MHz *)
      ~timeout:2_500_000 (* 0.2 s at the core clock, as on the Nexys *)
      ~layout:Layout.bram
      ~memory:Machine.Bram
      { Board.I.clock = core_clock; cpu_resetn = por_done; uart_rx = i.uart_rx }
  in
  let fault = s.unimplemented |: s.uncaught |: s.out_of_memory in
  let code =
    let c v = of_int ~width:8 v in
    mux2
      s.unimplemented
      (c 0xE2)
      (mux2
         s.uncaught
         (c 0xE1)
         (mux2
            s.out_of_memory
            (c 0xE3)
            (mux2
               s.host_call
               (c 0xA1)
               (mux2
                  s.running
                  (c 0xB1)
                  (mux2 s.halted (c 0xD0) (sel_bottom s.shown 8))))))
  in
  let display = Pmod_dtx2.create spec code in
  { O.led = fault &: (pwm_cnt.value <:. 2)
  ; uart_tx = s.uart_tx
  ; pmod_seg = display.seg
  ; pmod_sel = display.sel
  }
;;
