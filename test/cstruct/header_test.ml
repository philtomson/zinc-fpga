(* Build and parse IPv4 + UDP headers, as a network stack does for each
   packet: the measure of how many host calls number access costs. Build as
   cstruct_test.ml.

   With an argument in ZINC_PACKETS, that many packets (default 100). *)
let checksum h len =
  let sum = ref 0 in
  for i = 0 to (len / 2) - 1 do sum := !sum + Cstruct.BE.get_uint16 h (2 * i) done;
  let s = (!sum land 0xFFFF) + (!sum lsr 16) in
  lnot (s + (s lsr 16)) land 0xFFFF

let build p n =
  Cstruct.set_uint8 p 0 0x45;
  Cstruct.set_uint8 p 1 0;
  Cstruct.BE.set_uint16 p 2 60;
  Cstruct.BE.set_uint16 p 4 (n land 0xFFFF);
  Cstruct.BE.set_uint16 p 6 0;
  Cstruct.set_uint8 p 8 64;
  Cstruct.set_uint8 p 9 17;
  Cstruct.BE.set_uint16 p 10 0;
  Cstruct.BE.set_uint32 p 12 0x0A000001l;
  Cstruct.BE.set_uint32 p 16 (Int32.of_int (0x0A000000 + n));
  Cstruct.BE.set_uint16 p 10 (checksum p 20);
  Cstruct.BE.set_uint16 p 20 (1000 + n);
  Cstruct.BE.set_uint16 p 22 53;
  Cstruct.BE.set_uint16 p 24 40;
  Cstruct.BE.set_uint16 p 26 0

let parse p =
  if Cstruct.get_uint8 p 0 lsr 4 <> 4 || Cstruct.get_uint8 p 9 <> 17 || checksum p 20 <> 0
  then failwith "bad header";
  Cstruct.BE.get_uint16 p 20 + Cstruct.BE.get_uint16 p 22
  + Int32.to_int (Int32.logand (Cstruct.BE.get_uint32 p 16) 0xFFFFl)

let () =
  let packets =
    match Sys.getenv_opt "ZINC_PACKETS" with Some n -> int_of_string n | None -> 100
  in
  let p = Cstruct.create 60 in
  let total = ref 0 in
  for n = 1 to packets do
    build p n;
    total := !total + parse p
  done;
  Printf.printf "packets %d total %d\n" packets !total
