(* The AE350's side of the machine's serial protocol (host/protocol.ml), over the
   byte link. Addresses and counts are OCaml ints (a word address is under 2^24);
   the machine's 32-bit words are int32. *)

open Link_io

exception Timeout

let u8 b i = Char.code (Bytes.get b i)

let be32 b i =
  let open Int32 in
  logor (shift_left (of_int (u8 b i)) 24)
    (of_int ((u8 b (i + 1) lsl 16) lor (u8 b (i + 2) lsl 8) lor u8 b (i + 3)))

let packet_buf = Bytes.create 9

(* Writes are queued and sent as bulk runs (below) before anything else goes out, so the
   board sees everything in order. *)
let pending : (int * int32) list ref = ref []
let pending_count = ref 0

let raw_packet cmd address data =
  Bytes.set packet_buf 0 cmd;
  Bytes.set_int32_be packet_buf 1 (Int32.of_int address);
  Bytes.set_int32_be packet_buf 5 data;
  send_buf packet_buf 9

let flush () =
  if !pending <> [] then begin
    let sorted = List.stable_sort (fun (a, _) (b, _) -> compare a b) (List.rev !pending) in
    pending := []; pending_count := 0;
    (* Later writes to a word win: keep the last of each address. *)
    let rec runs = function
      | [] -> ()
      | (a, w) :: rest ->
        let rec take next acc = function
          | (a2, w2) :: more when a2 = next -> take (next + 1) (w2 :: acc) more
          | (a2, w2) :: more when a2 = next - 1 -> take next (w2 :: List.tl acc) more
          | rest -> List.rev acc, rest
        in
        let words, rest = take (a + 1) [ w ] rest in
        let n = List.length words in
        raw_packet 'Z' a (Int32.of_int n);
        let b = Bytes.create (4 * n) in
        List.iteri (fun k w -> Bytes.set_int32_be b (4 * k) w) words;
        send_buf b (4 * n);
        runs rest
    in
    runs sorted
  end

let packet cmd address data = flush (); raw_packet cmd address data

let recv mega =
  let b = recv_byte mega in
  if b < 0 then raise Timeout else b

let read_bytes_into b n mega = if recv_into b n mega < n then raise Timeout

let read_bytes n mega =
  let b = Bytes.create n in
  read_bytes_into b n mega;
  b

(* A query with a four-byte reply; queries change nothing, so ask again after a
   resync. *)
let query cmd address data =
  let rec go n =
    drain ();
    packet cmd address data;
    match read_bytes 4 300 with
    | b -> be32 b 0
    | exception Timeout when n > 1 -> resync (); go (n - 1)
  in
  go 3

(* The words a host call has read or written, valid while the core is stopped: reads fetch a
   chunk at a time (kept as the raw bytes), and writes update the chunk and are queued for the
   board. Forget it before the core runs again. *)
let chunk = 64
let slots = 16
let bases = Array.make slots (-1)
let data = Array.init slots (fun _ -> Bytes.create (4 * chunk))
let next_slot = ref 0
let forget () = Array.fill bases 0 slots (-1)

let find base =
  let rec go i = if i = slots then -1 else if bases.(i) = base then i else go (i + 1) in
  go 0

let slot_for address =
  let base = address - (address mod chunk) in
  let i = find base in
  if i >= 0 then i
  else begin
    flush ();
    let i = !next_slot in
    next_slot := (i + 1) mod slots;
    let rec go n =
      drain ();
      raw_packet 'B' base (Int32.of_int chunk);
      match read_bytes_into data.(i) (4 * chunk) 300 with
      | () -> ()
      | exception Timeout when n > 1 -> resync (); go (n - 1)
    in
    go 3;
    bases.(i) <- base;
    i
  end

let peek address = Bytes.get_int32_be data.(slot_for address) (4 * (address mod chunk))

let poke address w =
  let i = find (address - (address mod chunk)) in
  if i >= 0 then Bytes.set_int32_be data.(i) (4 * (address mod chunk)) w;
  pending := (address, w) :: !pending;
  incr pending_count;
  if !pending_count >= 512 then flush ()
