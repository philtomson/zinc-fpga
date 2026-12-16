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

let packets = ref 0
let raw_packet cmd address data =
  incr packets;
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
        let rec take next acc n = function
          | (a2, w2) :: more when a2 = next && n < 65535 -> take (next + 1) (w2 :: acc) (n + 1) more
          | (a2, w2) :: more when a2 = next - 1 -> take next (w2 :: List.tl acc) n more
          | rest -> List.rev acc, rest
        in
        let words, rest = take (a + 1) [ w ] 1 rest in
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

(* The words a host call has read or written, valid while the core is stopped: a miss fetches
   a few words (kept as the raw bytes), or many when it continues the previous fetch, as a
   program scanning a string or an array does; writes update the chunks and are queued for the
   board. Forget it before the core runs again. *)
let small = 8
let large = 64
let slots = 16
let bases = Array.make slots (-1)
let lens = Array.make slots 0
let data = Array.init slots (fun _ -> Bytes.create (4 * large))
let next_slot = ref 0
let last_end = ref (-1)
let cache_lo = ref max_int and cache_hi = ref 0   (* the words any slot has held *)
let forget () = Array.fill bases 0 slots (-1); last_end := -1; cache_lo := max_int; cache_hi := 0

let find address =
  let rec go i =
    if i = slots then -1
    else if bases.(i) >= 0 && address >= bases.(i) && address < bases.(i) + lens.(i) then i
    else go (i + 1) in
  go 0

let slot_for address =
  let i = find address in
  if i >= 0 then i
  else begin
    flush ();
    let base = address - (address mod small) in
    let len = if base = !last_end then large else small in
    let i = !next_slot in
    next_slot := (i + 1) mod slots;
    let rec go n =
      drain ();
      raw_packet 'B' base (Int32.of_int len);
      match read_bytes_into data.(i) (4 * len) 300 with
      | () -> ()
      | exception Timeout when n > 1 -> resync (); go (n - 1)
    in
    go 3;
    bases.(i) <- base;
    lens.(i) <- len;
    if base < !cache_lo then cache_lo := base;
    if base + len > !cache_hi then cache_hi := base + len;
    last_end := base + len;
    i
  end

let peek address =
  let i = slot_for address in
  Bytes.get_int32_be data.(i) (4 * (address - bases.(i)))

let poke address w =
  if address >= !cache_lo && address < !cache_hi then
    for i = 0 to slots - 1 do
      if bases.(i) >= 0 && address >= bases.(i) && address < bases.(i) + lens.(i) then
        Bytes.set_int32_be data.(i) (4 * (address - bases.(i))) w
    done;
  pending := (address, w) :: !pending;
  incr pending_count;
  if !pending_count >= 512 then flush ()

(* Bulk-write code words (the core's code memory) at a word address. *)
let bulk_code base (words : int32 array) =
  flush ();
  let n = Array.length words in
  raw_packet 'Y' base (Int32.of_int n);
  let b = Bytes.create (4 * n) in
  Array.iteri (fun k w -> Bytes.set_int32_be b (4 * k) w) words;
  send_buf b (4 * n)
