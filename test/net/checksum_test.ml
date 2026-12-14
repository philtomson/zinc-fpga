(* The Internet checksum zinc.exe computes for ZINC, against tcpip's C
   function: run natively and on ZINC and compare the output. *)
let () =
  let data = Cstruct.create 1600 in
  let x = ref 12345 in
  for i = 0 to 1599 do
    x := ((!x * 1103) + 12345) land 0xFFFFF;
    Cstruct.set_uint8 data i ((!x lsr 7) land 0xff)
  done;
  List.iter
    (fun (off, len) ->
      let part = Cstruct.sub data off len in
      Printf.printf "%d+%d %04x" off len (Tcpip_checksum.ones_complement part);
      (* The same bytes as a list, cut in two and in three. *)
      List.iter
        (fun cut ->
          if cut <= len then
            let a = Cstruct.sub part 0 cut and b = Cstruct.sub part cut (len - cut) in
            Printf.printf " %04x" (Tcpip_checksum.ones_complement_list [ a; b ]))
        [ 0; 1; 2; 7; 20 ];
      if len >= 5 then
        Printf.printf " %04x"
          (Tcpip_checksum.ones_complement_list
             [ Cstruct.sub part 0 3; Cstruct.sub part 3 1; Cstruct.sub part 4 (len - 4) ]);
      print_newline ())
    [ 0, 0; 0, 1; 0, 2; 1, 3; 0, 20; 3, 21; 5, 64; 2, 65; 0, 1500; 1, 1499 ];
  (* All ones: the sum wraps. *)
  let ones = Cstruct.create 1480 in
  Cstruct.memset ones 0xff;
  Printf.printf "%04x\n" (Tcpip_checksum.ones_complement ones)
