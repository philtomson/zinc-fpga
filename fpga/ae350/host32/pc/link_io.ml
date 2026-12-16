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

(* Files, read-only, from the PC. ZINC_PATH_MAP=FROM=TO rewrites paths starting with FROM. *)
let map_path p =
  match Sys.getenv_opt "ZINC_PATH_MAP" with
  | None -> p
  | Some m ->
    (match String.index_opt m '=' with
     | None -> p
     | Some i ->
       let from = String.sub m 0 i and into = String.sub m (i + 1) (String.length m - i - 1) in
       let lf = String.length from in
       if String.length p >= lf && String.sub p 0 lf = from then into ^ String.sub p lf (String.length p - lf)
       else p)

let files : (int, in_channel) Hashtbl.t = Hashtbl.create 16
let next_fd = ref 3
let fs_open path =
  if Sys.getenv_opt "HOST32_FILES" <> None then prerr_endline ("[open] " ^ path);
  match open_in_bin (map_path path) with
  | ic -> let fd = !next_fd in incr next_fd; Hashtbl.replace files fd ic; fd
  | exception Sys_error _ -> -1
let fs_read fd len =
  let ic = Hashtbl.find files fd in
  let b = Bytes.create len in
  let n = input ic b 0 len in
  Bytes.sub_string b 0 n
let fs_seek fd pos = seek_in (Hashtbl.find files fd) pos
let fs_size fd = in_channel_length (Hashtbl.find files fd)
let fs_close fd = (match Hashtbl.find_opt files fd with Some ic -> close_in ic | None -> ()); Hashtbl.remove files fd
let fs_exists p = Sys.file_exists (map_path p)
let fs_is_dir p = try Sys.is_directory (map_path p) with Sys_error _ -> false
let fs_read_dir p = try Array.to_list (Sys.readdir (map_path p)) with Sys_error _ -> []

let getenv name = Sys.getenv_opt name

let blob_send (_ : int) (_ : int) = failwith "no blob on the PC"
