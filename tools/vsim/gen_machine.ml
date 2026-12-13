open Hardcaml
open Zinc_fpga

let () =
  let bits = int_of_string Sys.argv.(1) in
  let module Top = Circuit.With_interface (Machine.I) (Machine.O) in
  Rtl.print Verilog
    (Top.create_exn ~name:"zmachine"
       (Machine.create ~layout:Zinc_isa.Layout.ddr
          ~memory:(Machine.Cached { code_index_bits = bits; data_index_bits = bits })))
