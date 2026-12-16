(* The AE350 loads and runs a program on the machine and answers its host calls,
   in OCaml with int32 words (the counterpart of rt/linkrun.c). The packets and
   the table of C call sites are in Image_data, from `zinc image`. *)

let () =
  Calls.write_out "host32\n";
  Runner.run ~packets:Image_data.packets ~prims:Image_data.prims
