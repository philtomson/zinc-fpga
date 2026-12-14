(* The frame link behind the zinc_net_* calls (Host_calls.net): each
   Ethernet frame is one UDP datagram on this computer, so that socat can
   carry them to a TAP device (test/net/ping.sh).

   ZINC_NET=udp:LOCAL:PEER, both port numbers on 127.0.0.1. Unset: there is
   no network. *)
open! Base

let connect ~local ~peer =
  let address port = Unix.ADDR_INET (Unix.inet_addr_loopback, port) in
  let socket = Unix.socket Unix.PF_INET Unix.SOCK_DGRAM 0 in
  Unix.bind socket (address local);
  let buffer = Bytes.create 65536 in
  let start = Unix.gettimeofday () in
  Host_calls.net :=
    Some
      { Host_calls.send =
          (fun frame ->
            ignore
              (Unix.sendto_substring socket frame 0 (String.length frame) [] (address peer) : int))
      ; receive =
          (fun ~timeout_ms ->
            let timeout = Float.of_int timeout_ms /. 1000. in
            match Unix.select [ socket ] [] [] timeout with
            | [], _, _ -> ""
            | _ ->
              let n = Unix.recv socket buffer 0 (Bytes.length buffer) [] in
              Bytes.To_string.sub buffer ~pos:0 ~len:n)
      ; time_ms = (fun () -> Float.iround_down_exn ((Unix.gettimeofday () -. start) *. 1000.))
      ; entropy =
          (fun n ->
            Stdio.In_channel.with_file "/dev/urandom" ~f:(fun random ->
              let bytes = Bytes.create n in
              match Stdio.In_channel.really_input random ~buf:bytes ~pos:0 ~len:n with
              | Some () -> Bytes.to_string bytes
              | None -> failwith "/dev/urandom ended"))
      }
;;

let init () =
  match Stdlib.Sys.getenv_opt "ZINC_NET" with
  | None | Some "" -> ()
  | Some spec ->
    (match String.split spec ~on:':' with
     | [ "udp"; local; peer ] -> connect ~local:(Int.of_string local) ~peer:(Int.of_string peer)
     | _ -> failwith ("ZINC_NET: expected udp:LOCAL:PEER, not " ^ spec))
;;
