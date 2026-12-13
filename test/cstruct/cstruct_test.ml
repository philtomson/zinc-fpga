(* Cstruct on the board. Not built by dune, as the project doesn't depend
   on cstruct. Compare the board's output with ocamlrun's:

     ocamlfind ocamlc -package cstruct -linkpkg cstruct_test.ml -o t.byte
     ocamlrun t.byte
     zinc.exe run t.byte *)
let p name c = Printf.printf "%-8s %S\n" name (Cstruct.to_string c)
let () =
  let a = Cstruct.of_string "hello, world" in
  p "of_str" a;
  let b = Cstruct.create 8 in
  Cstruct.memset b (Char.code '.');
  p "memset" b;
  Cstruct.blit a 0 b 2 4;
  p "blit" b;
  Cstruct.blit_from_string "XY" 0 b 0 2;
  p "from_str" b;
  Cstruct.blit_from_bytes (Bytes.of_string "Z") 0 b 7 1;
  p "from_byt" b;
  let by = Bytes.make 5 '-' in
  Cstruct.blit_to_bytes b 1 by 0 5;
  Printf.printf "to_bytes %S\n" (Bytes.to_string by);
  (* overlapping, both directions *)
  let o = Cstruct.of_string "0123456789" in
  Cstruct.blit o 0 o 2 7; p "overlap+" o;
  Cstruct.blit o 3 o 0 7; p "overlap-" o;
  Printf.printf "compare %d %d %d %b\n"
    (Cstruct.compare (Cstruct.of_string "abc") (Cstruct.of_string "abd"))
    (Cstruct.compare (Cstruct.of_string "abd") (Cstruct.of_string "abc"))
    (Cstruct.compare a (Cstruct.of_string "hello, world"))
    (Cstruct.equal (Cstruct.sub a 0 5) (Cstruct.of_string "hello"));
  let n = Cstruct.create 16 in
  Cstruct.BE.set_uint16 n 0 0xBEEF;
  Cstruct.BE.set_uint32 n 2 0x01020304l;
  Cstruct.LE.set_uint32 n 6 0x01020304l;
  Cstruct.LE.set_uint16 n 10 0xCAFE;
  Cstruct.set_uint8 n 12 200;
  Printf.printf "bytes   ";
  for i = 0 to 15 do Printf.printf "%02x" (Cstruct.get_uint8 n i) done;
  print_newline ();
  Printf.printf "get     %04x %lx %lx %04x\n" (Cstruct.BE.get_uint16 n 0) (Cstruct.BE.get_uint32 n 2)
    (Cstruct.LE.get_uint32 n 6) (Cstruct.LE.get_uint16 n 10);
  Cstruct.BE.set_uint64 n 0 0x1122334455667788L;
  Printf.printf "u64     %Lx %Lx\n" (Cstruct.BE.get_uint64 n 0) (Cstruct.LE.get_uint64 n 0);
  (match Cstruct.sub a 8 100 with
   | _ -> print_endline "no exception"
   | exception Invalid_argument _ -> print_endline "Invalid_argument");
  (* a bulk copy, to time *)
  let src = Cstruct.create 1500 and dst = Cstruct.create 1500 in
  Cstruct.memset src 7;
  for _ = 1 to 200 do Cstruct.blit src 0 dst 0 1500 done;
  Printf.printf "bulk    %b\n" (Cstruct.equal src dst)

(* A view of a bigarray (not of a Cstruct) is copied and filled by the host,
   and lengths of 0 and 1 by the core. *)
let () =
  let whole = Bigarray.(Array1.create char c_layout 12) in
  Bigarray.Array1.fill whole '-';
  let view = Cstruct.of_bigarray (Bigarray.Array1.sub whole 4 6) in
  let all = Cstruct.of_bigarray whole in
  Cstruct.memset view (Char.code 'v');
  p "fill_vw" all;
  Cstruct.blit_from_string "abcdef" 0 view 1 3;
  p "to_view" all;
  let out = Cstruct.create 6 in
  Cstruct.blit view 0 out 0 6;
  p "from_vw" out;
  Cstruct.blit_to_bytes view 1 (Bytes.create 3) 0 3;
  Cstruct.blit out 0 all 0 0;
  Cstruct.blit out 1 all 11 1;
  Cstruct.memset (Cstruct.sub all 0 1) (Char.code '1');
  Cstruct.memset (Cstruct.sub all 2 0) (Char.code '0');
  p "edges" all
