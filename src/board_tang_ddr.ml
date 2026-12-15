(* The Tang Retro Console (138K) with DDR3: the ZINC core with code and
   data caches in block RAM in front of the board's DDR3 (1 GiB, x32),
   through the Gowin DDR3 Memory Interface IP (fpga/tang_ddr_top.v,
   which owns the pins and clocks) via Ddr3_bridge, and the same UART
   loader protocol as the Nexys board (Board). The host no longer
   initialises the DRAM: the bridge waits for calibration itself.

   Clocking: the core runs at 12.5 MHz (input clock divided by 4;
   see [clock_div_bits] below) with the UART at 2 Mbaud. The first
   routed build ran the core at 50 MHz direct and failed timing by
   a wide margin (14 MHz achieved), wedging the core under load;
   12.5 MHz is what the routed placement closes at. Raise the clock
   once placement/timing improves.

   The display shows the same status codes as Board_tang, plus C0
   while the DDR3 is calibrating/priming. *)

open! Base
open Hardcaml
open Signal

module I = struct
  type 'a t =
    { clock : 'a [@rtlname "clk"]
    ; uart_rx : 'a [@rtlname "uart_rx"]
    ; dram_clock : 'a
    ; dram_clear : 'a
    ; calib_done : 'a
    ; dram_cmd_ready : 'a
    ; dram_wr_data_rdy : 'a
    ; dram_rd_data_valid : 'a
    ; dram_rd_data : 'a [@bits 256]
    }
  [@@deriving hardcaml]
end

module O = struct
  type 'a t =
    { led : 'a [@rtlname "led"]
    ; uart_tx : 'a [@rtlname "uart_tx"]
    ; pmod_seg : 'a [@bits 7] [@rtlname "pmod_seg"]
    ; pmod_sel : 'a [@rtlname "pmod_sel"]
    ; cmd : 'a [@bits 3]
    ; ddr_writing : 'a (* [cmd_en] and [wr_data_en] are made from these *)
    ; ddr_reading : 'a (* two in the top level *)
    ; addr : 'a [@bits 29]
    ; wr_data : 'a [@bits 256]
    ; init_done : 'a (* the bridge has verified the memory (DRAM domain); the AE350's arbiter waits for it *)
    }
  [@@deriving hardcaml]
end

(* 16K words per cache: the size that routes reliably. 32K (as on the
   Nexys DDR board) is worth retrying once the toplevel runs. *)
let memory = Machine.Cached { code_index_bits = 10; data_index_bits = 10 }

(* Core clock = input clock / 2^clock_div_bits (0 = direct). *)
let clock_div_bits = 2

let create (i : _ I.t) : _ O.t =
  let open Always in
  let spec = Reg_spec.create ~clock:i.clock () in
  let por_cnt = Variable.reg spec ~width:18 in
  let por_done = msb por_cnt.value in
  let pwm_cnt = Variable.reg spec ~width:4 in
  let core_clock =
    if clock_div_bits = 0
    then i.clock
    else (
      (* Hard clock divider on the global clock network, not a fabric
         counter: a several-thousand-load clock net in fabric is what
         the vendor router struggles with. Like the MMCM in
         clocking.ml, this exists only in the generated Verilog. *)
      let div =
        Instantiation.create
          ()
          ~name:"CLKDIV"
          ~instance:"clkdiv"
          ~parameters:
            [ Parameter.create
                ~name:"DIV_MODE"
                ~value:
                  (String (Int.to_string (1 lsl clock_div_bits)))
            ]
          ~inputs:[ "HCLKIN", i.clock; "RESETN", por_done; "CALIB", gnd ]
          ~outputs:[ "CLKOUT", 1 ]
      in
      Map.find_exn div "CLKOUT")
  in
  let core_spec = Reg_spec.create ~clock:core_clock () in
  compile
    [ por_cnt <-- mux2 por_done por_cnt.value (por_cnt.value +:. 1)
    ; pwm_cnt <-- pwm_cnt.value +:. 1
    ];
  let from_dram = Board.From_dram.Of_signal.wires () in
  let s =
    Board.create_impl
      ~clocks_per_bit:25
      ~per_bits:4 (* 25 cycles for 4 bits: 2 Mbaud at 12.5 MHz *)
      ~timeout:2_500_000 (* 0.2 s at the core clock *)
      ~layout:Layout.ddr
      ~memory
      ~dram:from_dram
      { Board.I.clock = core_clock
      ; cpu_resetn = por_done
      ; uart_rx = i.uart_rx
      }
  in
  let bridge =
    Ddr3_bridge.create
      { Ddr3_bridge.I.clock = core_clock
      ; clear = ~:por_done
      ; dram_clock = i.dram_clock
      ; dram_clear = i.dram_clear
      ; calib_done = i.calib_done
      ; mem_valid = s.to_dram.mem_valid
      ; mem_we = s.to_dram.mem_we
      ; mem_addr = s.to_dram.mem_addr
      ; mem_wdata = s.to_dram.mem_wdata
      ; cmd_ready = i.dram_cmd_ready
      ; wr_data_rdy = i.dram_wr_data_rdy
      ; rd_data_valid = i.dram_rd_data_valid
      ; rd_data = i.dram_rd_data
      }
  in
  let dram_ready = reg core_spec (reg core_spec bridge.init_done) in
  Board.From_dram.Of_signal.assign
    from_dram
    { Board.From_dram.mem_ready = bridge.mem_ready
    ; mem_rvalid = bridge.mem_rvalid
    ; mem_rdata = bridge.mem_rdata
    ; csr_done = vdd (* no control registers on this controller *)
    ; csr_rdata = zero 32
    ; init_done = dram_ready
    };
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
               (~:dram_ready)
               (c 0xC0)
               (mux2
                  s.host_call
                  (c 0xA1)
                  (mux2
                     s.running
                     (c 0xB1)
                     (mux2 s.halted (c 0xD0) (sel_bottom s.shown 8)))))))
  in
  let display = Pmod_dtx2.create spec code in
  { O.led = fault &: (pwm_cnt.value <:. 2)
  ; uart_tx = s.uart_tx
  ; pmod_seg = display.seg
  ; pmod_sel = display.sel
  ; cmd = bridge.cmd
  ; ddr_writing = bridge.writing
  ; ddr_reading = bridge.reading
  ; addr = bridge.addr
  ; wr_data = bridge.wr_data
  ; init_done = bridge.init_done
  }
;;
