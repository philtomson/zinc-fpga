(* Numbers in strings and bytes, which the core reads and writes itself: every
   size at every alignment and both ends, the cases it leaves to the host (out
   of range), and boxes made until the collector runs. Compare the output with
   ocamlrun's. *)
let failed f =
  try f () with Invalid_argument _ -> print_string " X"

let () =
  List.iter
    (fun size ->
      let b = Bytes.init size (fun i -> Char.chr ((i * 7 + 0x83) land 0xff)) in
      let tries =
        [ -1; -40; 0; 1; 2; 3; size - 8; size - 7; size - 5; size - 4; size - 3; size - 2;
          size - 1; size; 1000 ]
      in
      List.iter
        (fun i ->
          failed (fun () -> Printf.printf " %04x" (Bytes.get_uint16_le b i));
          failed (fun () -> Printf.printf " %lx" (Bytes.get_int32_le b i));
          failed (fun () -> Printf.printf " %Lx" (Bytes.get_int64_le b i));
          failed (fun () -> Printf.printf " %04x" (String.get_uint16_be (Bytes.to_string b) i));
          failed (fun () -> Printf.printf " %lx" (String.get_int32_be (Bytes.to_string b) i));
          failed (fun () -> Printf.printf " %Lx" (String.get_int64_be (Bytes.to_string b) i));
          failed (fun () -> Bytes.set_int16_le b i 0x1234);
          failed (fun () -> Bytes.set_int32_be b i 0x0a0b0c0dl);
          failed (fun () -> Bytes.set_int64_le b i 0x1122334455667788L);
          failed (fun () -> Bytes.set_uint16_be b i 0xfffe))
        tries;
      print_newline ();
      Bytes.iter (fun c -> Printf.printf "%02x" (Char.code c)) b;
      Printf.printf " %d\n" (Bytes.length b))
    [ 0; 1; 2; 7; 8; 9; 10; 11; 12; 13; 40 ];
  (* The last bytes of one block and the next block's header: a store must not
     disturb the neighbour. *)
  let a = Bytes.make 13 'a' and z = Bytes.make 13 'z' in
  Bytes.set_int64_le a 5 0x4141414141414141L;
  Bytes.set_int64_le z 0 0x4242424242424242L;
  Printf.printf "%s %s %d %d\n" (Bytes.to_string a) (Bytes.to_string z) (Bytes.length a)
    (Bytes.length z);
  let b = Bytes.init 64 Char.chr in
  let x32 = Bytes.get_int32_le b 5 and x64 = Bytes.get_int64_le b 11 in
  let bad = ref 0 in
  for i = 1 to 200_000 do
    let out = Bytes.create 24 in
    Bytes.set_int32_le out (i land 3) (Bytes.get_int32_le b 5);
    Bytes.set_int64_le out (8 + (i land 7)) (Bytes.get_int64_le b 11);
    if Bytes.get_int32_le out (i land 3) <> x32 || Bytes.get_int64_le out (8 + (i land 7)) <> x64
    then incr bad
  done;
  Printf.printf "bad %d\n" !bad
