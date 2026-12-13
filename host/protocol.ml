(* The host side of the board's UART protocol (see Zinc_fpga.Board).

   Everything here works over an abstract [link], so the same code drives the
   simulated board in the tests and the real board over the serial port. *)

open! Base
open Zinc_isa

type link =
  { send : string -> unit
  ; receive : int -> string (* exactly n bytes, or raise [Timeout] *)
  ; resync : unit -> unit
    (* After a timeout: wait until the board has dropped any partial packet,
       and discard anything still arriving. *)
  }

exception Timeout

(* Send a query whose reply is [bytes] long. Queries (ping, status, reads)
   change nothing on the board, so after a timeout (a byte lost on the line)
   it is safe to resynchronise and ask again. *)
let query ?(attempts = 3) link packet ~bytes =
  let rec go n =
    link.send packet;
    match link.receive bytes with
    | reply -> reply
    | exception Timeout when n > 1 ->
      link.resync ();
      go (n - 1)
  in
  go attempts
;;

type register =
  | Sp
  | Heap
  | Env
  | Globals
  | Display
  | Host_heap

let register_index = function
  | Sp -> 0
  | Heap -> 1
  | Env -> 2
  | Globals -> 3
  | Display -> 4
  | Host_heap -> 5
;;

let be32 v =
  String.init 4 ~f:(fun n -> Char.of_int_exn ((v lsr (8 * (3 - n))) land 0xFF))
;;

let get_be32 s pos =
  (Char.to_int s.[pos] lsl 24)
  lor (Char.to_int s.[pos + 1] lsl 16)
  lor (Char.to_int s.[pos + 2] lsl 8)
  lor Char.to_int s.[pos + 3]
;;

let packet command ~address ~data =
  String.of_char command ^ be32 (address land Layout.mask32) ^ be32 (data land Layout.mask32)
;;

let write_code ~address word = packet 'C' ~address ~data:word
let write_data ~address word = packet 'D' ~address ~data:word
let set register v = packet 'R' ~address:(register_index register) ~data:v
let go = packet 'G' ~address:0 ~data:0

(* Stop the core, whatever it is doing: e.g. a program a previous zinc
   started and then abandoned. *)
let reset_core = packet 'X' ~address:0 ~data:0

(* Finish a host call: set the heap pointer, then resume with [result]. *)
let host_continue ~result ~heap =
  set Host_heap heap ^ packet 'K' ~address:0 ~data:result
;;

(* Finish a host call by raising the exception [exn]. *)
let host_raise ~exn ~heap = set Host_heap heap ^ packet 'K' ~address:1 ~data:exn

(* Run the host call again with [words] of heap reserved. *)
let host_retry ~words = packet 'K' ~address:2 ~data:words

(* During a host call: point the core at a new global data block. *)
let set_globals v = packet 'K' ~address:3 ~data:v

let ping link = String.equal (query link (packet 'P' ~address:0 ~data:0) ~bytes:4) "ZINC"
let peek link address = get_be32 (query link (packet 'M' ~address ~data:0) ~bytes:4) 0

(* [count] consecutive data words from [address], in one round trip. *)
let peek_block link address ~count =
  let reply = query link (packet 'B' ~address ~data:count) ~bytes:(4 * count) in
  Array.init count ~f:(fun n -> get_be32 reply (4 * n))
;;

(* Memory for one host call: reads fetch the [chunk] words, aligned, around
   the one wanted (a round trip costs far more than the words, and host
   calls walk blocks downwards as often as up) and are cached; writes go straight to the board and update the cache. Valid only
   while the core is stopped. *)
(* Bulk writes: 'Y' (code) or 'Z' (data), then the words, 4 bytes each. *)
let bulk_write ~code ~address words =
  packet (if code then 'Y' else 'Z') ~address ~data:(Array.length words)
  ^ String.concat (Array.to_list (Array.map words ~f:(fun w -> be32 (w land 0xFFFF_FFFF))))
;;

(* (address, word) pairs as bulk writes of consecutive runs. *)
let bulk_writes ~code pairs =
  let max_run = 65535 in
  let rec runs acc = function
    | [] -> List.rev acc
    | (address, w) :: rest ->
      let rec take n next acc_words = function
        | (a, w) :: rest when a = next && n < max_run -> take (n + 1) (next + 1) (w :: acc_words) rest
        | rest -> List.rev acc_words, rest
      in
      let words, rest = take 1 (address + 1) [ w ] rest in
      runs (bulk_write ~code ~address (Array.of_list words) :: acc) rest
  in
  runs [] (List.sort pairs ~compare:(fun (a, _) (b, _) -> Int.compare a b))
;;

(* The memory a host call sees: [read_word], [write_word], [write_code] and
   [flush], which sends the writes, as bulk runs. Call [flush] before the
   core continues. *)
type host_memory =
  { read_word : int -> int
  ; write_word : int -> int -> unit
  ; write_code : int -> int -> unit
  ; flush : unit -> unit
  }

let cached_memory ?(chunk = 64) ?(known = []) ~(layout : Layout.t) link =
  let cache = Hashtbl.create (module Int) in
  List.iter known ~f:(fun (address, w) -> Hashtbl.set cache ~key:address ~data:w);
  let data_writes = Queue.create ()
  and code_writes = Queue.create () in
  let read_word address =
    match Hashtbl.find cache address with
    | Some w -> w
    | None ->
      let first = address - (address % chunk) in
      let count = Int.min chunk (layout.data_words - first) in
      (* Only fill slots that aren't already cached: a chunk fill must
         not overwrite words this call has written (still queued for
         flush, so the board still holds the old value there). *)
      Array.iteri (peek_block link first ~count) ~f:(fun n w ->
        let a = first + n in
        if not (Hashtbl.mem cache a) then Hashtbl.set cache ~key:a ~data:w);
      Hashtbl.find_exn cache address
  in
  let write_word address w =
    Queue.enqueue data_writes (address, w land Layout.mask32);
    Hashtbl.set cache ~key:address ~data:(w land Layout.mask32)
  in
  let write_code address w = Queue.enqueue code_writes (address, w land Layout.mask32) in
  let flush () =
    (* Later writes to the same word win: keep the last of each. *)
    let last q =
      let t = Hashtbl.create (module Int) in
      Queue.iter q ~f:(fun (a, w) -> Hashtbl.set t ~key:a ~data:w);
      Queue.clear q;
      Hashtbl.to_alist t
    in
    let packets =
      bulk_writes ~code:true (last code_writes) @ bulk_writes ~code:false (last data_writes)
    in
    if not (List.is_empty packets) then link.send (String.concat packets)
  in
  { read_word; write_word; write_code; flush }
;;

type status =
  { running : bool
  ; halted : bool
  ; unimplemented : bool
  ; uncaught : bool
  ; out_of_memory : bool
  ; host_call : bool
  ; dram_ready : bool (* the DDR2 is initialised *)
  ; has_dram : bool (* the board's memory is DDR2 behind caches *)
  ; opcode : int
  ; pc : int
  ; accu : int
  ; steps : int
  ; cycles : int
  ; collections : int
  ; globals : int (* the global data block, wherever the collector put it *)
  ; sp : int
  ; heap : int
  ; host_reserved : int
  }
[@@deriving sexp_of]

let parse_status r =
  let flags = Char.to_int r.[0] in
  { running = flags land 1 <> 0
  ; halted = flags land 2 <> 0
  ; unimplemented = flags land 4 <> 0
  ; uncaught = flags land 8 <> 0
  ; out_of_memory = flags land 16 <> 0
  ; host_call = flags land 32 <> 0
  ; dram_ready = flags land 64 <> 0
  ; has_dram = flags land 128 <> 0
  ; opcode = Char.to_int r.[1]
  ; pc = get_be32 r 2
  ; accu = get_be32 r 6
  ; steps = get_be32 r 10
  ; cycles = get_be32 r 14
  ; collections = get_be32 r 18
  ; globals = get_be32 r 22
  ; sp = get_be32 r 26
  ; heap = get_be32 r 30
  ; host_reserved = get_be32 r 34
  }
;;

let status link = parse_status (query link (packet 'S' ~address:0 ~data:0) ~bytes:38)

(* 'A': send with whatever lets the core go on (a continue packet, say). The
   board answers when the core next stops, or after half a second: the
   status, then the 4 words at sp. *)
let await_packet = packet 'A' ~address:0 ~data:0

let receive_await link =
  let r = link.receive (38 + 16) in
  parse_status r, Array.init 4 ~f:(fun n -> get_be32 r (38 + (4 * n)))
;;

(* Load an image into the board's memories and set the core's initial state.
   Packets are sent as one string so the link can stream them. *)
let load link (image : Image.t) =
  let code = bulk_writes ~code:true (List.mapi (Array.to_list image.code) ~f:(fun a w -> a, w)) in
  let data = bulk_writes ~code:false image.data in
  let registers =
    [ set Sp (Layout.stack_top image.layout)
    ; set Heap image.heap
    ; set Env image.env
    ; set Globals image.globals
    ]
  in
  link.send (String.concat (code @ data @ registers))
;;

(* Start the core and poll until it stops. *)
let run ?(poll = Fn.id) link =
  link.send go;
  let rec wait () =
    let s = status link in
    if s.running
    then (
      poll ();
      wait ())
    else s
  in
  wait ()
;;
