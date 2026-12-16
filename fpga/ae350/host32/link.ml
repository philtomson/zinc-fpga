(* The AE350's side of the machine's serial protocol (host/protocol.ml), over the
   byte link. Addresses and counts are OCaml ints (a word address is under 2^24);
   the machine's 32-bit words are int32. *)

external send_byte : int -> unit = "ae350_link_send"
external recv_byte : int -> int = "ae350_link_recv"
external select : int -> unit = "ae350_link_ctl"
external uart_put : int -> unit = "ae350_uart_put"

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

(* Drop whatever is waiting. *)
let drain () = while recv_byte 0 >= 0 do () done

(* After a timeout: give the machine time to drop a partial packet. *)
let resync () =
  for _ = 1 to 500 do drain (); ignore (recv_byte 1) done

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

let peek address = query 'M' address 0l
let poke address w = packet 'D' address w
