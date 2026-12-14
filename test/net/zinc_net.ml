(* Ethernet frames to and from the computer: zinc.exe serves these, and
   net_stubs.c does the same for a native run under ocamlrun. *)
external send : bytes -> int -> unit = "zinc_net_send"

(* [receive buffer timeout_ms] is the length of the frame put in [buffer], or
   0 if none arrived in time. *)
external receive : bytes -> int -> int = "zinc_net_receive"

external time_ms : unit -> int = "zinc_net_time_ms"

(* Fill the buffer with random bytes from the computer, to seed a generator. *)
external entropy : bytes -> unit = "zinc_net_entropy"
