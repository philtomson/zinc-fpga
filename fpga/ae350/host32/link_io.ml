(* The AE350's byte link to the machine and its console, as C primitives
   (rt/ae350_stubs.c). host32/pc/link_io.ml has the same interface over the
   board's serial port, for running the same code on the PC. *)

external send_byte : int -> unit = "ae350_link_send"
external recv_byte : int -> int = "ae350_link_recv"   (* the next byte, or -1 after this many million cycles *)
external recv_into : bytes -> int -> int -> int = "ae350_link_recv_into"   (* bytes received *)
external mcycle : unit -> int = "ae350_mcycle"   (* CPU cycles / 2, wrapping *)
external send_buf : bytes -> int -> unit = "ae350_link_send_buf"
external select : int -> unit = "ae350_link_ctl"       (* 1: the machine listens to the link, not the serial pin *)
external uart_put : int -> unit = "ae350_uart_put"
external uart_get : unit -> int = "ae350_uart_get"   (* the console's next byte, waiting for it *)

(* Drop whatever is waiting. *)
let trace = ref false
let drain () = while recv_byte 0 >= 0 do () done

(* After a timeout: give the machine time to drop a partial packet. *)
let resync () =
  for _ = 1 to 500 do drain (); ignore (recv_byte 1) done

(* The blob linked into the program (rt/ae350_stubs.c): the machine's load packets and the
   files, in DDR3, read in place. *)
external blob_send : int -> int -> unit = "ae350_blob_send"        (* offset, length: out over the link *)
external blob_string : int -> int -> string = "ae350_blob_string"  (* offset, length: a copy *)

(* Files, read-only: (path, offset in the blob, size), set by the program that bundles them. *)
let fs_table : (string * int * int) array ref = ref [||]
let open_files : (int, int * int * int ref) Hashtbl.t = Hashtbl.create 8   (* fd -> offset, size, position *)
let next_fd = ref 3

let find_file path =
  let t = !fs_table in
  let rec go i = if i >= Array.length t then None else (let (n, _, _) as e = t.(i) in if n = path then Some e else go (i + 1)) in
  go 0

let dir_prefix p = if p <> "" && p.[String.length p - 1] = '/' then p else p ^ "/"
let under dir name =
  let d = dir_prefix dir in
  let ld = String.length d in
  String.length name > ld && String.sub name 0 ld = d

let fs_open path =
  match find_file path with
  | None -> -1
  | Some (_, off, size) ->
    let fd = !next_fd in
    incr next_fd;
    Hashtbl.replace open_files fd (off, size, ref 0);
    fd
let fs_read fd len =
  let off, size, pos = Hashtbl.find open_files fd in
  let n = min len (size - !pos) in
  if n <= 0 then "" else (let s = blob_string (off + !pos) n in pos := !pos + n; s)
let fs_seek fd p = let _, _, pos = Hashtbl.find open_files fd in pos := p
let fs_size fd = let _, size, _ = Hashtbl.find open_files fd in size
let fs_close fd = Hashtbl.remove open_files fd
let fs_is_dir p = Array.exists (fun (n, _, _) -> under p n) !fs_table
let fs_exists p = find_file p <> None || fs_is_dir p
let fs_read_dir p =
  let ld = String.length (dir_prefix p) in
  List.sort_uniq compare
    (Array.fold_left (fun acc (n, _, _) ->
       if under p n then (let rest = String.sub n ld (String.length n - ld) in
                          (match String.index_opt rest '/' with Some i -> String.sub rest 0 i | None -> rest) :: acc)
       else acc) [] !fs_table)

let getenv (_ : string) : string option = None
