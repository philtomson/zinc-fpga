(* Ethernet frames to and from the computer: zinc.exe serves these, and
   net_stubs.c does the same for a native run under ocamlrun. *)
external send : bytes -> int -> unit = "zinc_net_send"

(* [receive buffer timeout_ms] is the length of the frame put in [buffer], or
   0 if none arrived in time. The buffer's last four bytes are not for frames. *)
external receive_frame : bytes -> int -> int = "zinc_net_receive"

external time_ms : unit -> int = "zinc_net_time_ms"

(* A host call takes milliseconds, so the clock is not read with one: each
   receive also leaves the time in the last four bytes of its buffer. [now_ms]
   is the time of the last receive. *)
let clock = ref (-1)

let receive buffer timeout_ms =
  let length = receive_frame buffer timeout_ms in
  clock := Int32.to_int (Bytes.get_int32_le buffer (Bytes.length buffer - 4));
  length

let now_ms () =
  if !clock < 0 then clock := time_ms ();
  !clock

(* Fill the buffer with random bytes from the computer, to seed a generator. *)
external entropy : bytes -> unit = "zinc_net_entropy"
