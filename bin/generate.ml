(* Print the Verilog for a top-level design on stdout:
     generate.exe blinky
     generate.exe board
     generate.exe ddr_test
     generate.exe zinc_ddr
     generate.exe tang_bram

   [--chain-muxes] leaves the core's multiplexers as [Always.compile] makes
   them, rather than flat ([Flat_always]). *)

open Hardcaml
open Zinc_fpga

let () =
  let argv =
    Array.of_list
      (List.filter
         (fun arg ->
           let chain = String.equal arg "--chain-muxes" in
           if chain then Flat_always.enabled := false;
           not chain)
         (Array.to_list Sys.argv))
  in
  match argv with
  | [| _; "blinky" |] ->
    let module Top = Circuit.With_interface (Blinky.I) (Blinky.O) in
    Rtl.print Verilog (Top.create_exn ~name:"top" (fun i -> Blinky.create i))
  | [| _; "board" |] ->
    let module Top = Circuit.With_interface (Board.I) (Board.O) in
    Rtl.print Verilog (Top.create_exn ~name:"top" Board.create_top)
  | [| _; "ddr_test" |] ->
    (* Instantiated by fpga/ddr_top.v next to the LiteDRAM core. *)
    let module Top = Circuit.With_interface (Ddr_test.I) (Ddr_test.O) in
    Rtl.print Verilog (Top.create_exn ~name:"ddr_test" (fun i -> Ddr_test.create i))
  | [| _; "zinc_ddr" |] ->
    (* Instantiated by fpga/zinc_ddr_top.v next to the LiteDRAM core. *)
    let module Top = Circuit.With_interface (Board_ddr.I) (Board_ddr.O) in
    Rtl.print Verilog (Top.create_exn ~name:"zinc_ddr" Board_ddr.create)
  | [| _; "tang_bram" |] ->
    (* Tang Retro Console 138K, block RAM only: the FPGA top itself. *)
    let module Top = Circuit.With_interface (Board_tang.I) (Board_tang.O) in
    Rtl.print Verilog (Top.create_exn ~name:"top" Board_tang.create)
  | [| _; "tang_ddr" |] ->
    (* Instantiated by fpga/tang_ddr_top.v next to the Gowin DDR3 IP. *)
    let module Top = Circuit.With_interface (Board_tang_ddr.I) (Board_tang_ddr.O) in
    Rtl.print Verilog (Top.create_exn ~name:"zinc_tang_ddr" Board_tang_ddr.create)
  | [| _; "ddr3_bridge" |] ->
    (* The DDR3 bridge alone, for the arbiter's simulation (fpga/ae350/sim). *)
    let module Top = Circuit.With_interface (Ddr3_bridge.I) (Ddr3_bridge.O) in
    Rtl.print Verilog (Top.create_exn ~name:"ddr3_bridge" Ddr3_bridge.create)
  | _ ->
    prerr_endline
      "usage: generate.exe [--chain-muxes] (blinky|board|ddr_test|zinc_ddr|tang_bram|tang_ddr|ddr3_bridge)";
    exit 2
;;
