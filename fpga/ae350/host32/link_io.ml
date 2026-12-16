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

(* Files, read-only. The AE350 has none yet; host32/pc/link_io.ml serves a directory of the PC. *)
let fs_open (_ : string) = -1                 (* a descriptor (3 or more), or -1 if there is no such file *)
let fs_read (_ : int) (_ : int) = ""          (* up to this many bytes; "" at the end *)
let fs_seek (_ : int) (_ : int) = ()
let fs_size (_ : int) = 0
let fs_close (_ : int) = ()
let fs_exists (_ : string) = false
let fs_is_dir (_ : string) = false
let fs_read_dir (_ : string) : string list = []

let getenv (_ : string) : string option = None
