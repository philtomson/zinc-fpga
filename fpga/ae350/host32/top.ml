(* The toplevel on the AE350: its load packets, its symbol tables and the standard library's
   .cmi files are all in the blob linked into this program (Bundle, from build-toplevel.sh). *)

let () =
  Link_io.fs_table := Bundle.files;
  let exe =
    { Calls.symb = Link_io.blob_string Bundle.symb_off Bundle.symb_len
    ; crcs = Link_io.blob_string Bundle.crcs_off Bundle.crcs_len
    ; prims = Bundle.prim_names
    ; code_words = Bundle.code_words } in
  Runner.run ~exe ~blob_len:Bundle.packets_len ~packets:"" ~prims:Bundle.prims ()
