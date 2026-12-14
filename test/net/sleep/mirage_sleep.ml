(* Sleeping is waiting for the main loop (stack.ml) to say the time has
   come: it collects new sleepers and uses the earliest as the timeout of
   its wait for a frame. *)
type t =
  { time : int64
  ; mutable canceled : bool
  ; thread : unit Lwt.u
  }

let registered = ref []

let new_sleepers () =
  let l = !registered in
  registered := [];
  l

let ns delay =
  let promise, thread = Lwt.task () in
  let s = { time = Int64.add (Mirage_mtime.elapsed_ns ()) delay; canceled = false; thread } in
  registered := s :: !registered;
  Lwt.on_cancel promise (fun () -> s.canceled <- true);
  promise
