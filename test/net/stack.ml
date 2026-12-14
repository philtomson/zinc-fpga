(* The MirageOS network libraries on ZINC: Ethernet, ARP, IPv4 and ICMP,
   answering ping at 10.0.0.2. *)
open Lwt.Syntax

module Ethif = Ethernet.Make (Netif)
module Arpv4 = Arp.Make (Ethif)
module Ipv4 = Static_ipv4.Make (Ethif) (Arpv4)
module Icmp = Icmpv4.Make (Ipv4)

(* Mirage_crypto_rng wants a generator before IPv4 picks a fragment id. This
   one is a counter run through a mixer: NOT random enough for TCP or for
   anything secret. *)
module Weak = struct
  type g = int ref

  let block = 1
  let create ?time:_ () = ref 0x2545F491
  let next g =
    let x = !g in
    let x = x lxor (x lsl 13) land 0x3FFF_FFFF in
    let x = x lxor (x lsr 17) in
    let x = x lxor (x lsl 5) land 0x3FFF_FFFF in
    g := x;
    x

  let generate_into ~g buffer ~off n =
    for i = off to off + n - 1 do Bytes.set buffer i (Char.chr (next g land 0xff)) done

  let reseed ~g seed = String.iter (fun c -> g := !g lxor Char.code c; ignore (next g)) seed
  let accumulate ~g:_ _ = `Acc ignore
  let seeded ~g:_ = true
  let pools = 0
end

let start net =
  let* ethif = Ethif.connect net in
  let* arp = Arpv4.connect ethif in
  let* ip =
    Ipv4.connect ~cidr:(Ipaddr.V4.Prefix.of_string_exn "10.0.0.2/24") ethif arp
  in
  let* icmp = Icmp.connect ip in
  let ignore_ip ~src:_ ~dst:_ _ = Lwt.return_unit in
  let ipv4 =
    Ipv4.input ip ~tcp:ignore_ip ~udp:ignore_ip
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
  Mirage_crypto_rng.set_default_generator (Mirage_crypto_rng.create (module Weak));
  let net = Netif.connect () in
  run net (start net)
