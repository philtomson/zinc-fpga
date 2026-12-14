(* The MirageOS network libraries on ZINC: Ethernet, ARP, IPv4, ICMP and
   TCP. It answers ping at 10.0.0.2 and serves a page on port 80. *)
open Lwt.Syntax

module Ethif = Ethernet.Make (Netif)
module Arpv4 = Arp.Make (Ethif)
module Ipv4 = Static_ipv4.Make (Ethif) (Arpv4)
module Icmp = Icmpv4.Make (Ipv4)
module Tcp = Tcp.Flow.Make (Ipv4)

(* TCP's sequence numbers and ports come from Mirage_crypto_rng's default
   generator: HMAC-DRBG over SHA-256 (all OCaml), seeded by the computer. *)
module Drbg = Mirage_crypto_rng.Hmac_drbg (Digestif.SHA256)

let seed () =
  let entropy = Bytes.create 32 in
  Zinc_net.entropy entropy;
  Mirage_crypto_rng.set_default_generator
    (Mirage_crypto_rng.create ~seed:(Bytes.to_string entropy) (module Drbg))

(* A web server for one page: enough HTTP for curl or a browser. Reads the
   request's header, answers, closes. *)
let requests = ref 0

let serve flow =
  let rec header so_far =
    let complete =
      let n = String.length so_far in
      let rec from i = i + 4 <= n && (String.sub so_far i 4 = "\r\n\r\n" || from (i + 1)) in
      from 0
    in
    if complete || String.length so_far > 4096 then Lwt.return (Some so_far)
    else
      let* r = Tcp.read flow in
      match r with
      | Ok (`Data data) -> header (so_far ^ Cstruct.to_string data)
      | Ok `Eof | Error _ -> Lwt.return None
  in
  let* request = header "" in
  match request with
  | None -> Tcp.close flow
  | Some request ->
    incr requests;
    let line =
      match String.index_opt request '\r' with
      | Some i -> String.sub request 0 i
      | None -> request
    in
    print_endline line;
    let body =
      Printf.sprintf "Hello from OCaml on ZINC.\nRequest %d: %s\n" !requests line
    in
    let response =
      Printf.sprintf
        "HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %d\r\n\r\n%s"
        (String.length body) body
    in
    let* _ = Tcp.write flow (Cstruct.of_string response) in
    Tcp.close flow

(* This machine can take more than a second to answer a SYN, so the other end
   sends it again. tcpip 9.0.1 answers a repeated SYN with a second half-open
   connection, under a new sequence number, in place of the first: the other
   end has already taken the first, and the connection never opens. So drop
   the repeats; TCP resends its own SYN-ACK if that was lost. *)
let syns = Hashtbl.create 16

let repeated_syn ~src packet =
  Cstruct.length packet >= 20
  && Cstruct.get_uint8 packet 13 land 0x12 = 0x02 (* SYN without ACK *)
  &&
  let key =
    ( Ipaddr.V4.to_string src
    , Cstruct.BE.get_uint16 packet 0
    , Cstruct.BE.get_uint16 packet 2
    , Cstruct.BE.get_uint32 packet 4 )
  in
  let now = Zinc_net.time_ms () in
  match Hashtbl.find_opt syns key with
  | Some seen when now - seen < 60_000 -> true
  | _ ->
    Hashtbl.replace syns key now;
    false

let start net =
  let* ethif = Ethif.connect net in
  let* arp = Arpv4.connect ethif in
  let* ip =
    Ipv4.connect ~cidr:(Ipaddr.V4.Prefix.of_string_exn "10.0.0.2/24") ethif arp
  in
  let* icmp = Icmp.connect ip in
  let* tcp = Tcp.connect ip in
  Tcp.listen tcp ~port:80 serve;
  let ignore_ip ~src:_ ~dst:_ _ = Lwt.return_unit in
  let tcp_input ~src ~dst packet =
    if repeated_syn ~src packet then Lwt.return_unit else Tcp.input tcp ~src ~dst packet
  in
  let ipv4 =
    Ipv4.input ip ~tcp:tcp_input ~udp:ignore_ip
      ~default:(fun ~proto ~src ~dst packet ->
        if proto = 1 then Icmp.input icmp ~src ~dst packet else Lwt.return_unit)
  in
  print_endline "listening on 10.0.0.2";
  let* result =
    Netif.listen net ~header_size:Ethernet.Packet.sizeof_ethernet
      (Ethif.input ethif ~arpv4:(Arpv4.input arp) ~ipv4 ~ipv6:(fun _ -> Lwt.return_unit))
  in
  match result with Ok () | Error _ -> Lwt.return_unit

(* Lwt's main loop: run what can run, then wait for a frame until the next
   sleeper is due. Gives up after [idle] ms without a frame or a timer. *)
let run net main =
  let idle = 30_000 in
  let buffer = Bytes.create 1600 in
  let sleepers = ref [] in
  let rec loop () =
    Lwt.wakeup_paused ();
    match Lwt.state main with
    | Lwt.Return () -> ()
    | Lwt.Fail e -> raise e
    | Lwt.Sleep ->
      sleepers :=
        List.filter
          (fun s -> not s.Mirage_sleep.canceled)
          (Mirage_sleep.new_sleepers () @ !sleepers);
      let now = Mirage_mtime.elapsed_ns () in
      let timeout =
        List.fold_left
          (fun t s ->
            let ms = Int64.to_int (Int64.div (Int64.sub s.Mirage_sleep.time now) 1_000_000L) in
            min t (max 0 ms))
          idle !sleepers
      in
      let timeout = if Lwt.paused_count () > 0 then 0 else timeout in
      let length = Zinc_net.receive buffer timeout in
      if length > 0 then Netif.deliver net buffer length;
      let now = Mirage_mtime.elapsed_ns () in
      let due, later = List.partition (fun s -> s.Mirage_sleep.time <= now) !sleepers in
      sleepers := later;
      List.iter
        (fun s -> if not s.Mirage_sleep.canceled then Lwt.wakeup_later s.Mirage_sleep.thread ())
        due;
      if length > 0 || due <> [] || Lwt.paused_count () > 0 || !sleepers <> [] then loop ()
  in
  loop ()

let () =
  seed ();
  let net = Netif.connect () in
  run net (start net)
