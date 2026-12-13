(* Rewrite compiled interfaces without zstd compression, so that the
   board's toplevel can read them: the host unmarshaller, like a plain
   ocamlrun, has no decompressor.

     uncompress_cmi.exe SRC_DIR DST_DIR

   Every .cmi under SRC_DIR is written to the same place under DST_DIR.
   A .cmi is a magic number followed by three marshaled values: the
   name and signature, the imported interfaces' digests, and the flags
   (typing/cmi_format.ml). The values are read and written back as they
   are, so sharing and the digests are unchanged. Link with
   compiler-libs.common for the decompressor. *)

let magic_length = String.length Config.cmi_magic_number

let convert src dst =
  In_channel.with_open_bin src (fun ic ->
    let magic = really_input_string ic magic_length in
    if magic <> Config.cmi_magic_number then failwith (src ^ ": not a .cmi of this compiler");
    Out_channel.with_open_bin dst (fun oc ->
      output_string oc magic;
      for _ = 1 to 3 do
        let value : Obj.t = input_value ic in
        Marshal.to_channel oc value [ Marshal.Compat_32 ]
      done))
;;

let count = ref 0

let rec walk src dst =
  if Sys.is_directory src
  then (
    if not (Sys.file_exists dst) then Sys.mkdir dst 0o755;
    Array.iter
      (fun name -> walk (Filename.concat src name) (Filename.concat dst name))
      (Sys.readdir src))
  else if Filename.check_suffix src ".cmi"
  then (
    convert src dst;
    incr count)
;;

let () =
  (* Referring to [Compression] links it, which installs the decompressor. *)
  if not Compression.compression_supported
  then failwith "this OCaml was built without zstd";
  match Sys.argv with
  | [| _; src; dst |] ->
    walk src dst;
    Printf.printf "%d interfaces written to %s\n" !count dst
  | _ ->
    prerr_endline "usage: uncompress_cmi SRC_DIR DST_DIR";
    exit 2
;;
