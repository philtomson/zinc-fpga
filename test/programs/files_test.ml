(* Files: write, read back, append, seek, rename, remove and errors, in a writable file system. *)

let say s = print_string s; print_newline ()

let () =
  let oc = open_out "zinc_files_a.txt" in
  output_string oc "first line\nsecond line\n";
  output_char oc 'x';
  output_string oc "yz\n";
  close_out oc;
  let ic = open_in "zinc_files_a.txt" in
  say (input_line ic);
  say (input_line ic);
  say (input_line ic);
  (try ignore (input_line ic) with End_of_file -> say "end of file");
  say (string_of_int (in_channel_length ic));
  seek_in ic 6;
  say (input_line ic);
  say (string_of_int (pos_in ic));
  close_in ic;
  (* append *)
  let oc = open_out_gen [ Open_wronly; Open_append; Open_creat ] 0o644 "zinc_files_a.txt" in
  output_string oc "appended\n";
  close_out oc;
  let ic = open_in_bin "zinc_files_a.txt" in
  say (string_of_int (in_channel_length ic));
  let buf = Bytes.create 8 in
  really_input ic buf 0 8;
  say (Bytes.to_string buf);
  close_in ic;
  (* truncate and binary ints *)
  let oc = open_out_bin "zinc_files_b.bin" in
  output_binary_int oc 258;
  output_binary_int oc (-2);
  close_out oc;
  let ic = open_in_bin "zinc_files_b.bin" in
  let a = input_binary_int ic in
  let b = input_binary_int ic in
  say (Printf.sprintf "%d %d" a b);
  close_in ic;
  say (string_of_bool (Sys.file_exists "zinc_files_a.txt"));
  Sys.rename "zinc_files_b.bin" "zinc_files_c.bin";
  say (string_of_bool (Sys.file_exists "zinc_files_b.bin"));
  say (string_of_bool (Sys.file_exists "zinc_files_c.bin"));
  Sys.remove "zinc_files_c.bin";
  Sys.remove "zinc_files_a.txt";
  say (string_of_bool (Sys.file_exists "zinc_files_a.txt"));
  (try ignore (open_in "zinc_files_none") with Sys_error m -> say m);
  (try Sys.remove "zinc_files_none" with Sys_error m -> say m);
  (* Printf to a file, Buffer contents *)
  let oc = open_out "zinc_files_d.txt" in
  Printf.fprintf oc "%d %s %.2f\n" 42 "forty-two" 3.14159;
  close_out oc;
  let ic = open_in "zinc_files_d.txt" in
  say (input_line ic);
  close_in ic;
  Sys.remove "zinc_files_d.txt"
