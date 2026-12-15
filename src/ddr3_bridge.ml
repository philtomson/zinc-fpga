(* From the core's clock domain to the Gowin DDR3 Memory Interface IP
   (fpga/tang_ddr_top.v): one request at a time, a whole 256-bit cache
   line per command -- exactly one word of the IP's user port, so
   unlike the LiteDRAM bridge (Dram_bridge) there are no beats.

   The two sides hand over with toggles through two-flop synchronisers,
   as in Dram_bridge: the core side sets up its request registers, then
   flips [req]; the DRAM side sees the flip, does the access, sets up
   the answer and flips [ack]. Each side's registers are stable while
   the other reads them.

   The DRAM side follows the IP's rules (tang-console-138k-notes
   doc 03): a write is a single-cycle [cmd_en] + [wr_data_en] pulsed
   only when [cmd_ready] and [wr_data_rdy] are both already high (a
   held [cmd_en] gets the write accepted several times); a read holds
   [cmd_en] until [cmd_ready], then one 256-bit word comes back.
   Addresses are in 32-bit units, so line n is at address n <<< 3.

   Before accepting requests the bridge latches calibration, waits
   ~42 ms (one larger design silently lost writes in a
   post-calibration window; the wait is free), then writes and reads
   back a pattern word as a primer. [init_done] goes high only after
   the primer verifies, and stays high. *)

open! Base
open Hardcaml
open Signal

module I = struct
  type 'a t =
    { clock : 'a (* the core's *)
    ; clear : 'a
    ; dram_clock : 'a (* the DDR IP's user clock (clk_out) *)
    ; dram_clear : 'a
    ; calib_done : 'a (* init_calib_complete, in the DRAM domain *)
      (* The caches' backing port (Memory.O / Machine.O). *)
    ; mem_valid : 'a
    ; mem_we : 'a
    ; mem_addr : 'a [@bits 32] (* 8-word lines *)
    ; mem_wdata : 'a [@bits 256]
      (* The DDR IP user port, in the DRAM domain. *)
    ; cmd_ready : 'a
    ; wr_data_rdy : 'a
    ; rd_data_valid : 'a
    ; rd_data : 'a [@bits 256]
    }
  [@@deriving hardcaml]
end

module O = struct
  type 'a t =
    { mem_ready : 'a
    ; mem_rvalid : 'a
    ; mem_rdata : 'a [@bits 256]
    ; init_done : 'a (* DRAM domain; synchronise before use elsewhere *)
      (* To the DDR IP. *)
    ; cmd : 'a [@bits 3]
    ; cmd_en : 'a
    ; addr : 'a [@bits 29]
    ; wr_data : 'a [@bits 256]
    ; wr_data_en : 'a
      (* The registers behind [cmd_en] and [wr_data_en], for a top level
         that makes those itself (fpga/tang_ddr_top.v). *)
    ; writing : 'a
    ; reading : 'a
    }
  [@@deriving hardcaml]
end

module Core_state = struct
  type t =
    | Idle
    | Waiting
    | Answer (* mem_ready this cycle; a read's data the next *)
    | Read_data
  [@@deriving compare, enumerate, sexp_of]
end

module Dram_state = struct
  type t =
    | Calib_wait
    | Post_wait (* the ~42 ms post-calibration wait *)
    | Primer_wr
    | Primer_rd
    | Primer_rd_wait
    | Ready
    | Write
    | Verify_cmd
    | Verify_wait
    | Read_cmd
    | Read_wait
    | Flush
    | Flush_primer
    | Flush_write
  [@@deriving compare, enumerate, sexp_of]
end

(* 42 ms at the 100 MHz user clock. *)
let post_wait_cycles = 4_200_000
let primer_pattern =
  concat_lsb (List.init 8 ~f:(fun _ -> of_int ~width:32 0xA5C33C5A))
;;

let create (i : _ I.t) : _ O.t =
  let open Always in
  let spec = Reg_spec.create ~clock:i.clock ~clear:i.clear () in
  let dspec = Reg_spec.create ~clock:i.dram_clock ~clear:i.dram_clear () in
  let sync spec x = reg spec (reg spec x) in
  (* Core side: the request, held until answered. *)
  let csm = State_machine.create (module Core_state) spec in
  let req = Variable.reg spec ~width:1 in
  let we = Variable.reg spec ~width:1 in
  let addr = Variable.reg spec ~width:32 in
  let wdata = Variable.reg spec ~width:256 in
  let ack_seen = Variable.reg spec ~width:1 in
  (* DRAM side: the answer, and the transfer in progress. *)
  let dsm = State_machine.create (module Dram_state) dspec in
  let ack = Variable.reg dspec ~width:1 in
  let req_seen = Variable.reg dspec ~width:1 in
  let answer = Variable.reg dspec ~width:256 in
  let xfer_we = Variable.reg dspec ~width:1 in
  let xfer_addr = Variable.reg dspec ~width:29 in
  let xfer_wdata = Variable.reg dspec ~width:256 in
  let wait_cnt = Variable.reg dspec ~width:23 in
  (* Read timeout: if a read command is lost (the 100 MHz paths to the
     IP are marginal in some placements), rd_data_valid never comes
     and the cache would stall forever. Re-issue the read instead:
     reads are idempotent, and ~29 cycles is the expected latency, so
     1024 cycles is a generous bound.

     Re-issuing after a timeout is delicate: if the first response
     was merely late, accepting the retry's response leaves a spare
     response in flight, which the next read would take for its own
     answer -- every following read then returns the previous line.
     (Confirmed on hardware: distinct lines at one cache index came
     back shifted by one read). Prevention: first expiry only opens
     a drain window (the late response, for the same address, is
     accepted as the answer; nothing else is in flight). Re-issue
     happens only on the second expiry; when a re-issued read
     completes, the bridge answers the core, then sits in a Flush
     state ignoring rd_data_valid until it has been quiet for 1024
     cycles, guaranteeing no spare response survives into the next
     transfer. Flush also precedes retrying a write after a verify
     mismatch. *)
  let rd_timeout = Variable.reg dspec ~width:10 in
  let rd_expired = rd_timeout.value ==: ones 10 in
  let timed_out = Variable.reg dspec ~width:1 in
  (* Set only when a read is actually re-issued (second expiry):
     a spare response may then follow, so completion goes via Flush.
     A response accepted during the drain window needs no flush. *)
  let reissued = Variable.reg dspec ~width:1 in
  (* Registered copies of the IP's read data/valid, with the compare
     against the expected line split into per-word equality bits
     registered a cycle later. Without this, the 256-bit compare in
     the wait states runs straight from the IP output into the next-
     state logic -- a long carry chain that failed 100 MHz timing
     in every placement from E3 on. [rd_valid2_r] aligns with [eq_r].
     [rd_data_r] is loaded only while [rd_data_valid] is high, so it
     still holds the response then: the IP's data bus means nothing
     outside that cycle. *)
  let rd_data_r = Variable.reg dspec ~width:256 in
  let rd_valid_r = Variable.reg dspec ~width:1 in
  let rd_valid2_r = Variable.reg dspec ~width:1 in
  let eq_r = Array.init 8 ~f:(fun _ -> Variable.reg dspec ~width:1) in
  let rd_eq =
    eq_r.(0).value &: eq_r.(1).value &: eq_r.(2).value &: eq_r.(3).value
    &: eq_r.(4).value &: eq_r.(5).value &: eq_r.(6).value &: eq_r.(7).value
  in
  let ack_synced = sync spec ack.value in
  let req_synced = sync dspec req.value in
  let line_addr a = sel_bottom (sll a 3) 29 in
  (* [dsm] is in a state that writes, or one that issues a read: registers,
     so that the IP's command inputs are one LUT from flip-flops. Decoding
     them from the state took three, and that path to [app_en] missed
     100 MHz in some placements. Every change of state goes through [go],
     which keeps them in step. *)
  let writing = Variable.reg dspec ~width:1 in
  let reading = Variable.reg dspec ~width:1 in
  let wr_go = writing.value &: i.cmd_ready &: i.wr_data_rdy in
  (* The same for the states that load the wide registers: with their
     enables decoded from the state, or from the 23-bit end-of-wait
     compare, the paths to those 500 flip-flops were the slowest in the
     DRAM domain. *)
  let ready = Variable.reg dspec ~width:1 in
  let priming = Variable.reg dspec ~width:1 in (* Post_wait *)
  let primer_reading = Variable.reg dspec ~width:1 in (* Primer_rd_wait *)
  let read_waiting = Variable.reg dspec ~width:1 in (* Read_wait *)
  let wait_done = Variable.reg dspec ~width:1 in
  let go (state : Dram_state.t) =
    let flag b = if b then vdd else gnd in
    proc
      [ dsm.set_next state
      ; writing <-- flag (match state with Write | Primer_wr -> true | _ -> false)
      ; reading <-- flag (match state with Read_cmd | Primer_rd | Verify_cmd -> true | _ -> false)
      ; ready <-- flag (match state with Ready -> true | _ -> false)
      ; priming <-- flag (match state with Post_wait -> true | _ -> false)
      ; primer_reading <-- flag (match state with Primer_rd_wait -> true | _ -> false)
      ; read_waiting <-- flag (match state with Read_wait -> true | _ -> false)
      ]
  in
  (* Read-data pipeline: register the IP outputs, then per-word
     equality against the expected line (primer pattern in
     Primer_rd_wait, the write being verified otherwise). *)
  Flat_always.compile
    ([ when_ i.rd_data_valid [ rd_data_r <-- i.rd_data ]
     ; rd_valid_r <-- i.rd_data_valid
     ; rd_valid2_r <-- rd_valid_r.value
     ; wait_done <-- (wait_cnt.value ==:. post_wait_cycles - 1)
       (* The transfer registers follow the request while the bridge is
          [Ready]; they are only used after it leaves, by when [req_synced]
          has shown that the core's side is stable. *)
     ; when_
         ready.value
         [ xfer_we <-- we.value
         ; xfer_addr <-- line_addr addr.value
         ; xfer_wdata <-- wdata.value
         ]
     ; when_ priming.value [ xfer_wdata <-- primer_pattern ]
     ; when_ (read_waiting.value &: rd_valid2_r.value) [ answer <-- rd_data_r.value ]
     ]
     @ (let target = mux2 primer_reading.value primer_pattern xfer_wdata.value in
        Array.to_list
          (Array.mapi eq_r ~f:(fun k r ->
               r <-- (rd_data_r.value.:[ (32 * k) + 31, 32 * k ]
                      ==: target.:[ (32 * k) + 31, 32 * k ])))));
  Flat_always.compile
    [ csm.switch
        [ ( Idle
          , [ when_
                i.mem_valid
                [ we <-- i.mem_we
                ; addr <-- i.mem_addr
                ; wdata <-- i.mem_wdata
                ; req <-- ~:(req.value)
                ; csm.set_next Waiting
                ]
            ] )
        ; ( Waiting
          , [ when_
                (ack_synced <>: ack_seen.value)
                [ ack_seen <-- ack_synced
                ; csm.set_next Answer
                ]
            ] )
        ; ( Answer
          , [ if_ we.value [ csm.set_next Idle ] [ csm.set_next Read_data ] ] )
        ; Read_data, [ csm.set_next Idle ]
        ]
    ; dsm.switch
        [ ( Calib_wait
          , [ when_ i.calib_done [ wait_cnt <--. 0; go Post_wait ] ]
          )
        ; ( Post_wait
          , [ wait_cnt <-- wait_cnt.value +:. 1
            ; when_ wait_done.value [ go Primer_wr ]
            ] )
        ; ( Primer_wr
          , [ when_
                wr_go
                [ timed_out <--. 0; reissued <--. 0; go Primer_rd ]
            ] )
        ; ( Primer_rd
          , [ when_
                i.cmd_ready
                [ rd_timeout <--. 0; go Primer_rd_wait ]
            ] )
        ; ( Primer_rd_wait
          , [ if_
                rd_valid2_r.value
                [ timed_out <--. 0
                ; reissued <--. 0
                ; rd_timeout <--. 0
                ; if_
                    rd_eq
                    [ if_
                        reissued.value
                        [ go Flush ]
                        [ go Ready ]
                    ]
                    [ if_
                        reissued.value
                        [ go Flush_primer ]
                        [ go Primer_wr ]
                    ]
                ]
                [ rd_timeout <-- rd_timeout.value +:. 1
                ; when_
                    rd_expired
                    [ rd_timeout <--. 0
                    ; if_
                        timed_out.value
                        [ reissued <--. 1; go Primer_rd ]
                        [ timed_out <--. 1 ]
                    ]
                ]
            ] )
        ; ( Ready
          , [ when_
                (req_synced <>: req_seen.value)
                [ req_seen <-- req_synced
                ; timed_out <--. 0
                ; reissued <--. 0
                ; if_
                    we.value
                    [ go Write ]
                    [ go Read_cmd ]
                ]
            ] )
        ; ( Write
          , [ when_
                wr_go
                [ timed_out <--. 0; reissued <--. 0; go Verify_cmd ]
            ] )
        ; (* Read the line back and compare: a write the IP never
             accepted (marginal 100 MHz paths) must not be reported
             done. Reads are idempotent, so retrying the write on a
             mismatch is safe. *)
          ( Verify_cmd
          , [ when_
                i.cmd_ready
                [ rd_timeout <--. 0; go Verify_wait ]
            ] )
        ; ( Verify_wait
          , [ if_
                rd_valid2_r.value
                [ rd_timeout <--. 0
                ; if_
                    rd_eq
                    [ ack <-- ~:(ack.value)
                    ; timed_out <--. 0
                    ; reissued <--. 0
                    ; if_
                        reissued.value
                        [ go Flush ]
                        [ go Ready ]
                    ]
                    [ if_
                        reissued.value
                        [ timed_out <--. 0; reissued <--. 0; go Flush_write ]
                        [ go Write ]
                    ]
                ]
                [ rd_timeout <-- rd_timeout.value +:. 1
                ; when_
                    rd_expired
                    [ rd_timeout <--. 0
                    ; if_
                        timed_out.value
                        [ reissued <--. 1; go Verify_cmd ]
                        [ timed_out <--. 1 ]
                    ]
                ]
            ] )
        ; ( Read_cmd
          , [ when_
                i.cmd_ready
                [ rd_timeout <--. 0; go Read_wait ]
            ] )
        ; ( Read_wait
          , [ if_
                rd_valid2_r.value
                [ ack <-- ~:(ack.value)
                ; rd_timeout <--. 0
                ; timed_out <--. 0
                ; reissued <--. 0
                ; if_
                    reissued.value
                    [ go Flush ]
                    [ go Ready ]
                ]
                [ rd_timeout <-- rd_timeout.value +:. 1
                ; when_
                    rd_expired
                    [ rd_timeout <--. 0
                    ; if_
                        timed_out.value
                        [ reissued <--. 1; go Read_cmd ]
                        [ timed_out <--. 1 ]
                    ]
                ]
            ] )
        ; (* Flush: a re-issued read completed, so a spare response
             may still arrive. Ignore rd_data_valid until it has
             been quiet for a full timeout window, then move on. *)
          ( Flush
          , [ if_
                rd_valid_r.value
                [ rd_timeout <--. 0 ]
                [ rd_timeout <-- rd_timeout.value +:. 1
                ; when_ rd_expired [ go Ready ]
                ]
            ] )
        ; ( Flush_primer
          , [ if_
                rd_valid_r.value
                [ rd_timeout <--. 0 ]
                [ rd_timeout <-- rd_timeout.value +:. 1
                ; when_ rd_expired [ go Primer_wr ]
                ]
            ] )
        ; ( Flush_write
          , [ if_
                rd_valid_r.value
                [ rd_timeout <--. 0 ]
                [ rd_timeout <-- rd_timeout.value +:. 1
                ; when_ rd_expired [ go Write ]
                ]
            ] )
        ]
    ];
  { O.mem_ready = csm.is Answer
  ; mem_rvalid = csm.is Read_data
  ; mem_rdata = answer.value
  ; init_done =
      dsm.is Ready |: dsm.is Write |: dsm.is Verify_cmd |: dsm.is Verify_wait
      |: dsm.is Read_cmd |: dsm.is Read_wait |: dsm.is Flush
      |: dsm.is Flush_write
  ; cmd = mux2 writing.value (zero 3) (of_int ~width:3 1)
  ; cmd_en = wr_go |: reading.value
  ; addr = xfer_addr.value
  ; wr_data = xfer_wdata.value
  ; wr_data_en = wr_go
  ; writing = writing.value
  ; reading = reading.value
  }
;;
