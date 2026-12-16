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

let send_word w =
  for k = 3 downto 0 do
    send_byte (Int32.to_int (Int32.logand (Int32.shift_right_logical w (8 * k)) 0xFFl))
  done

let packet cmd address data =
  send_byte (Char.code cmd);
  send_word (Int32.of_int address);
  send_word data

let recv mega =
  let b = recv_byte mega in
  if b < 0 then raise Timeout else b

let read_bytes n mega =
  let b = Bytes.create n in
  for i = 0 to n - 1 do Bytes.set b i (Char.chr (recv mega)) done;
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

(* A block of words: a read-only query, asked again after a resync. *)
let peek_block address count =
  let rec go n =
    drain ();
    packet 'B' address (Int32.of_int count);
    match read_bytes (4 * count) 300 with
    | b -> Array.init count (fun k -> be32 b (4 * k))
    | exception Timeout when n > 1 -> resync (); go (n - 1)
  in
  go 3

(* The words a host call has read or written, valid while the core is stopped: reads fetch a
   chunk at a time, and writes go straight to the board and update the cache. Forget it before
   the core runs again. *)
let chunk = 64
let cache : (int, int32) Hashtbl.t = Hashtbl.create 1024
let forget () = Hashtbl.reset cache

let peek address =
  match Hashtbl.find_opt cache address with
  | Some w -> w
  | None ->
    let first = address - (address mod chunk) in
    let words = peek_block first chunk in
    Array.iteri (fun k w -> if not (Hashtbl.mem cache (first + k)) then Hashtbl.add cache (first + k) w) words;
    Hashtbl.find cache address

let poke address w = packet 'D' address w; Hashtbl.replace cache address w
