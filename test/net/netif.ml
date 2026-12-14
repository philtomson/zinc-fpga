(* Mirage_net.S over the frame link. [listen] only notes the callback: the
   main loop receives the frames and calls [deliver]. *)
type error = Mirage_net.Net.error

let pp_error = Mirage_net.Net.pp_error

type t =
  { mac : Macaddr.t
  ; stats : Mirage_net.stats
  ; out : bytes
  ; mutable handler : (Cstruct.t -> unit Lwt.t) option
  }

let mtu _ = 1500
let frame_size = 1514

let connect () =
  { mac = Macaddr.of_string_exn "02:00:00:00:00:02"
  ; stats = Mirage_net.Stats.create ()
  ; out = Bytes.create frame_size
  ; handler = None
  }

let disconnect _ = Lwt.return_unit
let mac t = t.mac

let write t ~size fill =
  if size > frame_size then Lwt.return (Error `Invalid_length)
  else begin
    let frame = Cstruct.create size in
    let length = fill frame in
    Cstruct.blit_to_bytes frame 0 t.out 0 length;
    Zinc_net.send t.out length;
    Mirage_net.Stats.tx t.stats (Int64.of_int length);
    Lwt.return (Ok ())
  end

let listen t ~header_size:_ handler =
  t.handler <- Some handler;
  fst (Lwt.wait ())

let deliver t buffer length =
  match t.handler with
  | None -> ()
  | Some handler ->
    Mirage_net.Stats.rx t.stats (Int64.of_int length);
    (* A copy: the stack may keep it. *)
    let frame = Cstruct.create length in
    Cstruct.blit_from_bytes buffer 0 frame 0 length;
    Lwt.async (fun () -> handler frame)

let get_stats_counters t = t.stats
let reset_stats_counters t = Mirage_net.Stats.reset t.stats
