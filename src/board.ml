(* Top level for the Nexys A7: the ZINC core plus a UART loader.

   [create] is the logic, clocked by [clock]; [create_top] adds the clock
   generation used on the FPGA. The host talks to the board over the USB-UART with fixed 9-byte packets:

     command (1 byte) | address (4 bytes, big-endian) | data (4 bytes, big-endian)

   'C'  write code word [data] at [address]
   'D'  write data word [data] at [address]
   'R'  set register [address] to [data]: 0 sp, 1 heap, 2 env, 3 globals
        (the core's initial state), 4 the 7-segment display, 5 the heap pointer
        to resume a host call with
   'G'  start the core
   'K'  finish a host call with result [data]; with [address] 1, raise the
        exception [data] instead; with [address] 2, run the call again with
        [data] heap words reserved; with [address] 3, don't finish but set
        the core's global data pointer to [data] (caml_realloc_global)
   'M'  read data word [address]                  -> 4 bytes
   'B'  read [data] data words from [address]     -> 4 bytes each (1..65535)
   'S'  status                                      -> 38 bytes:
        flags (bit 0 running, 1 halted, 2 unimplemented, 3 uncaught exception,
        4 out of memory, 5 waiting for a host call), opcode, pc, accu,
        instructions executed, cycles, garbage collections, the globals
        pointer (which the collector moves), sp, the heap pointer, and the
        heap words reserved for the current host call
   'A'  await: the status once the core stops (or after 0.5 s), then the
        4 words at sp                                  -> 38 + 16 bytes
   'P'  ping                                        -> "ZINC"
   'X'  reset the core, whatever it is doing (memory is left alone)
   'Y'  bulk code write: [data] words (1..65535) from [address] follow, 4 bytes
        each, big-endian, with no packet framing
   'Z'  the same for data
   'W'  write DDR2 controller register [address] (a byte address) -> "k"
   'Q'  read DDR2 controller register [address]                  -> 4 bytes

   Status flags bit 7: the board has DDR2 (code and data are cached in front
   of it; the host must initialise it with 'W' and 'Q' first); bit 6: the
   DDR2 is initialised. Each command waits for the memory to be idle (a
   cache miss can hold it for a while).

   Replies are big-endian too. Memory can only be written or read while the
   core is stopped. If a packet stops part-way (no byte for [timeout] cycles),
   the partial packet is discarded, so the host can always resynchronise.

   The 7-segment display shows the number of instructions executed, in hex,
   until the host sets it with 'R' 4. LED 0 is running, LED 1 halted, LED 2
   unimplemented opcode, LED 3 uncaught exception, and LEDs 15-8 the current
   opcode. *)

open! Base
open Hardcaml
open Signal

module I = struct
  type 'a t =
    { clock : 'a [@rtlname "CLK100MHZ"]
    ; cpu_resetn : 'a [@rtlname "CPU_RESETN"]
    ; uart_rx : 'a [@rtlname "UART_TXD_IN"] (* named from the host's side *)
    }
  [@@deriving hardcaml]
end

module O = struct
  type 'a t =
    { led : 'a [@bits 16] [@rtlname "LED"]
    ; uart_tx : 'a [@rtlname "UART_RXD_OUT"]
    ; an : 'a [@bits 8] [@rtlname "AN"]
    ; ca : 'a [@rtlname "CA"]
    ; cb : 'a [@rtlname "CB"]
    ; cc : 'a [@rtlname "CC"]
    ; cd : 'a [@rtlname "CD"]
    ; ce : 'a [@rtlname "CE"]
    ; cf : 'a [@rtlname "CF"]
    ; cg : 'a [@rtlname "CG"]
    ; dp : 'a [@rtlname "DP"]
    }
  [@@deriving hardcaml]
end

module State = struct
  type t =
    | Receive
    | Bulk
    | Command
    | Peek_address
    | Peek_data
    | Register
    | Await
    | Respond
    | Respond_wait
  [@@deriving compare, enumerate, sexp_of]
end

let response_bytes = 38

(* What the board exchanges with a DDR2 bridge (Dram_bridge), if it has one:
   the caches' backing memory, and register accesses for the host. *)
module To_dram = struct
  type 'a t =
    { mem_valid : 'a
    ; mem_we : 'a
    ; mem_addr : 'a [@bits 32]
    ; mem_wdata : 'a [@bits 256]
    ; csr_start : 'a
    ; csr_we : 'a
    ; csr_addr : 'a [@bits 32]
    ; csr_wdata : 'a [@bits 32]
    }
  [@@deriving hardcaml]
end

module From_dram = struct
  type 'a t =
    { mem_ready : 'a
    ; mem_rvalid : 'a
    ; mem_rdata : 'a [@bits 256]
    ; csr_done : 'a
    ; csr_rdata : 'a [@bits 32]
    ; init_done : 'a (* synchronised to the board's clock *)
    }
  [@@deriving hardcaml]
end

(* No DDR2: register accesses complete at once and read 0. *)
let no_dram =
  { From_dram.mem_ready = gnd
  ; mem_rvalid = gnd
  ; mem_rdata = zero 256
  ; csr_done = vdd
  ; csr_rdata = zero 32
  ; init_done = gnd
  }
;;

(* The board logic before pin mapping: the LED bus, UART TX, the 7-segment
   anode/segment signals of the Nexys display, the value it shows, the core
   status flags a simpler display may want, and the DRAM port. [create_with]
   packs this into [O]; other boards (Board_tang) map it onto their pins. *)
type internal =
  { led_bus : Signal.t
  ; uart_tx : Signal.t
  ; an : Signal.t
  ; seg : Signal.t
  ; shown : Signal.t
  ; running : Signal.t
  ; halted : Signal.t
  ; unimplemented : Signal.t
  ; uncaught : Signal.t
  ; out_of_memory : Signal.t
  ; host_call : Signal.t
  ; to_dram : Signal.t To_dram.t
  }
;;

let create_impl
  ?(clocks_per_bit = 868)
  ?per_bits
  ?(timeout = 10_000_000)
  ~layout
  ~memory
  ?dram
  (i : _ I.t)
  : internal
  =
  let has_dram = Option.is_some dram in
  let dram = Option.value dram ~default:no_dram in
  let open Always in
  (* The reset button (and, on the FPGA, the MMCM's LOCKED) is asynchronous
     to the clock. Synchronise it through two registers before it becomes
     the synchronous clear of every register in the design. Driving the clear
     straight from LOCKED was nextpnr's critical path: 30 ns of routing. *)
  let reset =
    let free = Reg_spec.create ~clock:i.clock () in
    reg free (reg free ~:(i.cpu_resetn))
  in
  let spec = Reg_spec.create ~clock:i.clock ~clear:reset () in
  let uart = Uart.Rx.create ?per_bits ~clocks_per_bit spec i.uart_rx in
  (* Bytes wait in a FIFO until the state machine takes them, so that none
     is lost while a command waits for memory (a cache miss on the DDR2 can
     take as long as a byte on the line). *)
  let rx_take = Variable.wire ~default:gnd in
  let rx_fifo =
    Fifo.create
      ~showahead:true
      ~capacity:32
      ~clock:i.clock
      ~clear:reset
      ~wr:uart.valid
      ~d:uart.data
      ~rd:rx_take.value
      ()
  in
  let rx = { Uart.Rx.valid = ~:(rx_fifo.empty); data = rx_fifo.q } in
  let sm = State_machine.create (module State) spec in
  let reg width = Variable.reg spec ~width in
  let packet = reg 72 in
  let received = reg 4 in
  let idle = reg (Int.ceil_log2 (timeout + 1)) in
  let init_sp = reg 32 in
  let init_heap = reg 32 in
  let init_env = reg 32 in
  let init_globals = reg 32 in
  let display = reg 32 in
  let display_set = reg 1 in
  let host_heap = reg 32 in
  let peek_addr = reg Layout.data_bits in
  let peek_left = reg 16 in
  let await_count = reg 25 in (* words still to send for 'M' or 'B' *)
  let response = reg (8 * response_bytes) in
  let to_send = reg 6 in
  let start = Variable.wire ~default:gnd in
  let host_continue = Variable.wire ~default:gnd in
  let host_raise = Variable.wire ~default:gnd in
  let host_retry = Variable.wire ~default:gnd in
  let core_reset = Variable.wire ~default:gnd in
  let code_we = Variable.wire ~default:gnd in
  let data_we = Variable.wire ~default:gnd in
  let host_set_globals = Variable.wire ~default:gnd in
  (* Bulk writes: the next address, words still to come, the word being
     assembled (bytes so far) and whether it waits to be written. *)
  let bulk_code = reg 1 in
  let bulk_addr = reg 32 in
  let bulk_left = reg 16 in
  let bulk_word = reg 32 in
  let bulk_bytes = reg 2 in
  let bulk_pending = reg 1 in
  let bulk_data = reg 32 in
  let peek_re = Variable.wire ~default:gnd in
  let csr_start = Variable.wire ~default:gnd in
  let send = Variable.wire ~default:gnd in
  let command = sel_top packet.value 8 in
  let address = packet.value.:[63, 32] in
  let data = packet.value.:[31, 0] in
  let machine =
    Machine.create
      ~layout
      ~memory
      { Machine.I.clock = i.clock
      ; clear = reset |: core_reset.value
      ; start = start.value
      ; init_sp = init_sp.value
      ; init_heap = init_heap.value
      ; init_env = init_env.value
      ; init_globals = init_globals.value
      ; load_code_we = code_we.value
      ; load_code_addr = sel_bottom (mux2 bulk_pending.value bulk_addr.value address) Layout.code_bits
      ; load_code_data = mux2 bulk_pending.value bulk_data.value data
      ; load_data_we = data_we.value
      ; load_data_addr = sel_bottom (mux2 bulk_pending.value bulk_addr.value address) Layout.data_bits
      ; load_data_data = mux2 bulk_pending.value bulk_data.value data
      ; peek_re = peek_re.value
      ; peek_addr = peek_addr.value
      ; mem_ready = dram.mem_ready
      ; mem_rvalid = dram.mem_rvalid
      ; mem_rdata = dram.mem_rdata
      ; host_set_globals = host_set_globals.value
      ; host_continue = host_continue.value
      ; host_result = data
      ; host_heap = host_heap.value
      ; host_raise = host_raise.value
      ; host_retry = host_retry.value
      }
  in
  let core = machine.core in
  let tx = Uart.Tx.create ?per_bits ~clocks_per_bit spec ~send:send.value ~data:(sel_top response.value 8) in
  let steps = reg 32 in
  let cycles = reg 32 in
  let char c = of_int ~width:8 (Char.to_int c) in
  let reply ~bytes value =
    (* Left-align the reply in [response]; bytes go out from the top. *)
    let aligned = sll (uresize value (8 * response_bytes)) (8 * (response_bytes - bytes)) in
    [ response <-- aligned
    ; to_send <--. bytes
    ; sm.set_next Respond
    ]
  in
  let done_ = [ received <--. 0; sm.set_next Receive ] in
  let status =
    (concat_msb
    [ of_bool has_dram
    ; dram.init_done
    ; core.host_call
    ; core.out_of_memory
    ; core.uncaught
    ; core.unimplemented
    ; core.halted
    ; core.running
    ; core.opcode
    ; core.pc
    ; core.accu
    ; steps.value
    ; cycles.value
    ; core.collections
    ; core.globals
    ; core.sp
    ; core.heap
    ; core.host_reserved
    ])
  in
  compile
    [ (* Performance counters, cleared on start. *)
      if_
        start.value
        [ steps <--. 0; cycles <--. 0 ]
        [ when_ core.running [ cycles <-- cycles.value +:. 1 ]
        ; when_ core.at_instruction [ steps <-- steps.value +:. 1 ]
        ]
    ; (* A bulk word is written as soon as memory is free; the next one is
         20 us of UART away. *)
      when_
        (bulk_pending.value &: ~:(machine.busy))
        [ if_ bulk_code.value [ code_we <-- vdd ] [ data_we <-- vdd ]
        ; bulk_pending <--. 0
        ; bulk_addr <-- bulk_addr.value +:. 1
        ]
    ; sm.switch
        [ ( Bulk
          , [ idle <-- idle.value +:. 1
            ; when_ (idle.value ==:. timeout) [ received <--. 0; idle <--. 0; sm.set_next Receive ]
            ; when_
                rx.valid
                [ rx_take <-- vdd
                ; bulk_word <-- sel_bottom bulk_word.value 24 @: rx.data
                ; bulk_bytes <-- bulk_bytes.value +:. 1
                ; idle <--. 0
                ; when_
                    (bulk_bytes.value ==:. 3)
                    [ bulk_data <-- sel_bottom bulk_word.value 24 @: rx.data
                    ; bulk_pending <--. 1
                    ; bulk_left <-- bulk_left.value -:. 1
                    ; when_ (bulk_left.value ==:. 1) [ received <--. 0; sm.set_next Receive ]
                    ]
                ]
            ] )
        ; ( Receive
          , [ idle <-- idle.value +:. 1
            ; when_ (idle.value ==:. timeout) [ received <--. 0; idle <--. 0 ]
            ; when_
                rx.valid
                [ rx_take <-- vdd
                ; packet <-- sel_bottom packet.value 64 @: rx.data
                ; received <-- received.value +:. 1
                ; idle <--. 0
                ; when_ (received.value ==:. 8) [ sm.set_next Command ]
                ]
            ] )
        ; ( Command
          , [ when_ ~:(machine.busy) [ switch
                command
                [ char 'C', [ code_we <-- vdd ] @ done_
                ; char 'D', [ data_we <-- vdd ] @ done_
                ; ( char 'Y'
                  , [ bulk_code <--. 1
                    ; bulk_addr <-- address
                    ; bulk_left <-- sel_bottom data 16
                    ; bulk_bytes <--. 0
                    ; idle <--. 0
                    ; if_ (sel_bottom data 16 ==:. 0) done_ [ sm.set_next Bulk ]
                    ] )
                ; ( char 'Z'
                  , [ bulk_code <--. 0
                    ; bulk_addr <-- address
                    ; bulk_left <-- sel_bottom data 16
                    ; bulk_bytes <--. 0
                    ; idle <--. 0
                    ; if_ (sel_bottom data 16 ==:. 0) done_ [ sm.set_next Bulk ]
                    ] )
                ; ( char 'R'
                  , [ switch
                        (sel_bottom address 3)
                        [ of_int ~width:3 0, [ init_sp <-- data ]
                        ; of_int ~width:3 1, [ init_heap <-- data ]
                        ; of_int ~width:3 2, [ init_env <-- data ]
                        ; of_int ~width:3 3, [ init_globals <-- data ]
                        ; of_int ~width:3 4, [ display <-- data; display_set <--. 1 ]
                        ; of_int ~width:3 5, [ host_heap <-- data ]
                        ]
                    ]
                    @ done_ )
                ; char 'G', [ start <-- vdd; display_set <--. 0 ] @ done_
                ; ( char 'K'
                  , [ switch
                        (sel_bottom address 2)
                        [ of_int ~width:2 0, [ host_continue <-- vdd ]
                        ; of_int ~width:2 1, [ host_raise <-- vdd ]
                        ; of_int ~width:2 2, [ host_retry <-- vdd ]
                        ; of_int ~width:2 3, [ host_set_globals <-- vdd ]
                        ]
                    ]
                    @ done_ )
                ; ( char 'M'
                  , [ peek_addr <-- sel_bottom address Layout.data_bits
                    ; peek_left <--. 1
                    ; received <--. 0
                    ; sm.set_next Peek_address
                    ] )
                ; ( char 'B'
                  , [ peek_addr <-- sel_bottom address Layout.data_bits
                    ; peek_left <-- sel_bottom data 16
                    ; received <--. 0
                    ; if_
                        (sel_bottom data 16 ==:. 0)
                        [ sm.set_next Receive ]
                        [ sm.set_next Peek_address ]
                    ] )
                ; char 'S', [ received <--. 0 ] @ reply ~bytes:38 status
                ; ( char 'A'
                  , [ received <--. 0; await_count <--. 0; sm.set_next Await ] )
                ; char 'X', [ core_reset <-- vdd ] @ done_
                ; char 'W', [ csr_start <-- vdd; received <--. 0; sm.set_next Register ]
                ; char 'Q', [ csr_start <-- vdd; received <--. 0; sm.set_next Register ]
                ; ( char 'P'
                  , [ received <--. 0 ]
                    @ reply ~bytes:4 (concat_msb (List.map [ 'Z'; 'I'; 'N'; 'C' ] ~f:char)) )
                ]
            ; (* Unknown command: drop it. *)
              when_
                (List.fold
                   [ 'C'; 'D'; 'R'; 'G'; 'K'; 'M'; 'B'; 'S'; 'P'; 'X'; 'W'; 'Q'; 'Y'; 'Z'; 'A' ]
                   ~init:vdd
                   ~f:(fun acc c -> acc &: (command <>: char c)))
                done_
            ] ] )
        ; (* 'A': the status once the core stops (or after a while, so the
             host hears from us), then the 4 words at sp: the arguments of
             most host calls. *)
          ( Await
          , [ await_count <-- await_count.value +:. 1
            ; when_
                ((~:(core.running) &: ~:(machine.busy)) |: (await_count.value ==:. 25_000_000))
                (reply ~bytes:38 status
                 @ [ peek_addr <-- sel_bottom (core.sp -:. 1) Layout.data_bits
                   ; peek_left <--. 5
                   ])
            ] )
        ; ( Register
          , [ when_
                dram.csr_done
                [ if_
                    (command ==: char 'W')
                    (reply ~bytes:1 (char 'k'))
                    (reply ~bytes:4 dram.csr_rdata)
                ]
            ] )
        ; (* The peek address goes to the RAM this cycle; data is ready next. *)
          Peek_address, [ peek_re <-- vdd; sm.set_next Peek_data ]
        ; Peek_data, [ when_ ~:(machine.busy) (reply ~bytes:4 machine.peek_data) ]
        ; ( Respond
          , [ if_
                (to_send.value ==:. 0)
                [ (* Block reads: on to the next word, if any. *)
                  if_
                    (peek_left.value >:. 1)
                    [ peek_left <-- peek_left.value -:. 1
                    ; peek_addr <-- peek_addr.value +:. 1
                    ; sm.set_next Peek_address
                    ]
                    [ peek_left <--. 0; sm.set_next Receive ]
                ]
                [ when_ ~:(tx.busy) [ send <-- vdd; sm.set_next Respond_wait ] ]
            ] )
        ; ( Respond_wait
          , [ (* [tx.busy] rises the cycle after [send]. *)
              response <-- sll response.value 8
            ; to_send <-- to_send.value -:. 1
            ; sm.set_next Respond
            ] )
        ]
    ];
  let shown = mux2 display_set.value display.value steps.value in
  let seven = Seven_seg.create spec shown in
  { led_bus =
      concat_msb
        [ core.opcode
        ; zero 2
        ; dram.init_done
        ; machine.busy
        ; core.uncaught
        ; core.unimplemented
        ; core.halted
        ; core.running
        ]
  ; uart_tx = tx.tx
  ; an = seven.an
  ; seg = seven.seg
  ; shown
  ; running = core.running
  ; halted = core.halted
  ; unimplemented = core.unimplemented
  ; uncaught = core.uncaught
  ; out_of_memory = core.out_of_memory
  ; host_call = core.host_call
  ; to_dram =
      { To_dram.mem_valid = machine.mem_valid
      ; mem_we = machine.mem_we
      ; mem_addr = machine.mem_addr
      ; mem_wdata = machine.mem_wdata
      ; csr_start = csr_start.value
      ; csr_we = command ==: char 'W'
      ; csr_addr = address
      ; csr_wdata = data
      }
  }
;;

let create_with
  ?(clocks_per_bit = 868)
  ?(timeout = 10_000_000)
  ~layout
  ~memory
  ?dram
  (i : _ I.t)
  : _ O.t * _ To_dram.t
  =
  let s =
    create_impl ~clocks_per_bit ~timeout ~layout ~memory ?dram i
  in
  ( { O.led = s.led_bus
    ; uart_tx = s.uart_tx
    ; an = s.an
    ; ca = s.seg.:(0)
    ; cb = s.seg.:(1)
    ; cc = s.seg.:(2)
    ; cd = s.seg.:(3)
    ; ce = s.seg.:(4)
    ; cf = s.seg.:(5)
    ; cg = s.seg.:(6)
    ; dp = vdd
    }
  , s.to_dram )
;;

(* The block RAM board. *)
let create ?clocks_per_bit ?timeout (i : _ I.t) : _ O.t =
  fst (create_with ?clocks_per_bit ?timeout ~layout:Layout.bram ~memory:Machine.Bram i)
;;

(* The design as it goes on the FPGA: the logic above, clocked at 50 MHz from
   the MMCM and held in reset until the MMCM has locked. The UART runs at
   2 Mbaud: exactly 25 clocks per bit at 50 MHz. *)
let create_top (i : _ I.t) : _ O.t =
  let clocking = Clocking.mhz_50 i.clock in
  create
    ~clocks_per_bit:25
    ~timeout:5_000_000
    { i with clock = clocking.clock; cpu_resetn = i.cpu_resetn &: clocking.locked }
;;
