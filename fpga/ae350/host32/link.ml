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
(* Writes queued for the board: addresses in an int array and the words in raw bytes, so a
   poke allocates nothing (a list of boxed words was promoted out of the 16 KB minor heap by
   every collection, which was half of the host's time). *)
let pend_max = 512
let pend_addr = Array.make pend_max 0
let pend_data = Bytes.create (4 * pend_max)
let pend_n = ref 0

let packets = ref 0
let raw_packet cmd address data =
  incr packets;
  Bytes.set packet_buf 0 cmd;
  Bytes.set_int32_be packet_buf 1 (Int32.of_int address);
  Bytes.set_int32_be packet_buf 5 data;
  send_buf packet_buf 9

(* In bytecode every bounds-checked array access (a.(i)) is a call into C and Bytes.blit another;
   Array.unsafe_get and Bytes.unsafe_get/set are single opcodes. The indices below are in range
   by construction, so the hot loops use those. *)
let flush () =
  let n = !pend_n in
  if n > 0 then begin
    pend_n := 0;
    (* By address; equal addresses stay in write order, so the last write wins below. *)
    let idx = Array.init n (fun i -> i) in
    Array.stable_sort (fun i j -> compare (Array.unsafe_get pend_addr i : int) (Array.unsafe_get pend_addr j)) idx;
    let k = ref 0 in
    while !k < n do
      let first = Array.unsafe_get pend_addr (Array.unsafe_get idx !k) in
      let j = ref (!k + 1) and last = ref first in
      while !j < n && !j - !k < 65535
            && (Array.unsafe_get pend_addr (Array.unsafe_get idx !j) = !last || Array.unsafe_get pend_addr (Array.unsafe_get idx !j) = !last + 1) do
        last := Array.unsafe_get pend_addr (Array.unsafe_get idx !j); incr j
      done;
      let words = !last - first + 1 in
      let b = Bytes.create (4 * words) in
      for t = !k to !j - 1 do
        let i = Array.unsafe_get idx t in
        let src = 4 * i and dst = 4 * (Array.unsafe_get pend_addr i - first) in
        Bytes.unsafe_set b dst (Bytes.unsafe_get pend_data src);
        Bytes.unsafe_set b (dst + 1) (Bytes.unsafe_get pend_data (src + 1));
        Bytes.unsafe_set b (dst + 2) (Bytes.unsafe_get pend_data (src + 2));
        Bytes.unsafe_set b (dst + 3) (Bytes.unsafe_get pend_data (src + 3))
      done;
      raw_packet 'Z' first (Int32.of_int words);
      send_buf b (4 * words);
      k := !j
    done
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
(* The slot the last peek used, as plain ints: a run of peeks in one chunk costs two compares. *)
let cur_base = ref (-1) and cur_end = ref (-1) and cur_data = ref (Bytes.create 0)
let forget () =
  Array.fill bases 0 slots (-1); last_end := -1; cache_lo := max_int; cache_hi := 0;
  cur_base := -1; cur_end := -1

let find address =
  let rec go i =
    if i = slots then -1
    else if Array.unsafe_get bases i >= 0 && address >= Array.unsafe_get bases i && address < Array.unsafe_get bases i + Array.unsafe_get lens i then i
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
  if address >= !cur_base && address < !cur_end then
    Bytes.get_int32_be !cur_data (4 * (address - !cur_base))
  else begin
    let i = slot_for address in
    cur_base := Array.unsafe_get bases i; cur_end := Array.unsafe_get bases i + Array.unsafe_get lens i; cur_data := Array.unsafe_get data i;
    Bytes.get_int32_be !cur_data (4 * (address - !cur_base))
  end

let poke address w =
  if address >= !cache_lo && address < !cache_hi then
    for i = 0 to slots - 1 do
      if Array.unsafe_get bases i >= 0 && address >= Array.unsafe_get bases i && address < Array.unsafe_get bases i + Array.unsafe_get lens i then
        Bytes.set_int32_be (Array.unsafe_get data i) (4 * (address - Array.unsafe_get bases i)) w
    done;
  Array.unsafe_set pend_addr !pend_n address;
  Bytes.set_int32_be pend_data (4 * !pend_n) w;
  incr pend_n;
  if !pend_n >= pend_max then flush ()

(* Bulk-write code words (the core's code memory) at a word address. *)
let bulk_code base (words : int32 array) =
  flush ();
  let n = Array.length words in
  raw_packet 'Y' base (Int32.of_int n);
  let b = Bytes.create (4 * n) in
  Array.iteri (fun k w -> Bytes.set_int32_be b (4 * k) w) words;
  send_buf b (4 * n)
