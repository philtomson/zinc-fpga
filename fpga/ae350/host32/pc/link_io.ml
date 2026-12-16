(* The AE350's link and console (../link_io.ml) over the board's serial port. *)

let trace = ref false
let link : Zinc_host.Protocol.link option ref = ref None
let timeout : float ref ref = ref (ref 5.0)

let attach l t = link := Some l; timeout := t
let get () = match !link with Some l -> l | None -> failwith "no board"

let out = Buffer.create 4096
let flush_out () =
  if Buffer.length out > 0 then begin
    (get ()).Zinc_host.Protocol.send (Buffer.contents out);
    Buffer.clear out
  end

let send_byte b = Buffer.add_char out (Char.chr (b land 0xFF))

let recv_byte mega =
  flush_out ();
  !timeout := if mega = 0 then 0.002 else max 0.5 (float_of_int mega /. 800.);
  match (get ()).Zinc_host.Protocol.receive 1 with
  | s -> Char.code s.[0]
  | exception Zinc_host.Protocol.Timeout -> -1

let select _ = ()
let uart_get () = flush stdout; match input_char stdin with c -> Char.code c | exception End_of_file -> 4
let uart_put c = if c <> 13 then print_char (Char.chr c)
let drain () = flush_out (); while recv_byte 0 >= 0 do () done
let resync () = flush_out (); (get ()).Zinc_host.Protocol.resync ()

let recv_into b n mega =
  flush_out ();
  !timeout := max 0.5 (float_of_int mega /. 800.);
  let got = ref 0 in
  (try
     while !got < n do
       let s = (get ()).Zinc_host.Protocol.receive (n - !got) in
       Bytes.blit_string s 0 b !got (String.length s);
       got := !got + String.length s
     done
   with Zinc_host.Protocol.Timeout -> ());
  !got

let mcycle () = 0

let send_buf b n = Buffer.add_subbytes out b 0 n
