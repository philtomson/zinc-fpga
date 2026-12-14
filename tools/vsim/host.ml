(* The host side of the Verilator simulation: the machine runs in
   sim.cpp, and host calls are serviced here over a pipe, with real file
   I/O. See run.sh. *)
open! Base
open Zinc_isa
open Zinc_fpga
open Zinc_host

let unix_system () =
  let map_path p = p in
  let fds = Hashtbl.create (module Int) in
  Hashtbl.set fds ~key:0 ~data:Unix.stdin;
  Hashtbl.set fds ~key:1 ~data:Unix.stdout;
  Hashtbl.set fds ~key:2 ~data:Unix.stderr;
  let next = ref 3 in
  let fd n = Hashtbl.find_exn fds n in
  let flag = function
    | "rdonly" -> Some Unix.O_RDONLY
    | "wronly" -> Some Unix.O_WRONLY
    | "append" -> Some Unix.O_APPEND
    | "creat" -> Some Unix.O_CREAT
    | "trunc" -> Some Unix.O_TRUNC
    | "excl" -> Some Unix.O_EXCL
    | "nonblock" -> Some Unix.O_NONBLOCK
    | _ -> None
  in
  { Host_calls.open_file =
      (fun path ~flags ->
        let path = map_path path in
        match Unix.openfile path (List.filter_map flags ~f:flag) 0o644 with
        | d ->
          let n = !next in
          Int.incr next;
          Hashtbl.set fds ~key:n ~data:d;
          Ok n
        | exception Unix.Unix_error (e, _, _) ->
          Error (path ^ ": " ^ Unix.error_message e))
  ; read =
      (fun ~fd:n ~len ->
        if n = 0 then Stdio.Out_channel.flush Stdio.stdout;
        let b = Bytes.create len in
        let got = try Unix.read (fd n) b 0 len with Unix.Unix_error _ -> 0 in
        Bytes.To_string.sub b ~pos:0 ~len:got)
  ; seek = (fun ~fd:n pos -> ignore (Unix.lseek (fd n) pos Unix.SEEK_SET : int))
  ; size = (fun ~fd:n -> (Unix.fstat (fd n)).st_size)
  ; close =
      (fun ~fd:n ->
        Option.iter (Hashtbl.find fds n) ~f:Unix.close;
        Hashtbl.remove fds n)
  ; file_exists = (fun p -> Stdlib.Sys.file_exists (map_path p))
  ; is_directory = (fun p -> Stdlib.Sys.is_directory (map_path p))
  ; read_directory = (fun p -> Array.to_list (Stdlib.Sys.readdir (map_path p)))
  ; getcwd = Unix.getcwd
  ; time = Unix.gettimeofday
  ; isatty = (fun ~fd:n -> Unix.isatty (fd n))
  }
;;


let () =
  let argv = Base.Sys.get_argv () in
  let byte = argv.(1) and sim = argv.(2) in
  let layout = Layout.ddr in
  let image = Image.create ~layout (Bytecode_exe.read byte) in
  let from_sim, to_sim = Unix.open_process_args sim [| sim |] in
  let send fmt = Printf.ksprintf (fun l -> Stdlib.output_string to_sim (l ^ "\n")) fmt in
  let receive () =
    Stdlib.flush to_sim;
    Stdlib.input_line from_sim
  in
  let code_base = Memory.code_base_word in
  Array.iteri image.code ~f:(fun pc v -> send "M %d %d" (code_base + pc) (v land Layout.mask32));
  List.iter image.data ~f:(fun (a, v) -> send "M %d %d" a (v land Layout.mask32));
  send "S %d %d %d %d %d" (Layout.stack_top layout) image.heap image.env image.globals
    (Array.length image.code);
  let memory =
    { Host_calls.read_word =
        (fun a ->
           send "r %d" a;
           Int.of_string (receive ()))
    ; write_word = (fun a v -> send "w %d %d" a (v land Layout.mask32))
    ; write_code = (fun a v -> send "c %d %d" a (v land Layout.mask32))
    }
  in
  let system = unix_system () in
  let output =
    { Host_calls.write =
        (fun ~fd s -> if fd = 2 then Stdio.eprintf "%s%!" s else Stdio.printf "%s%!" s)
    ; flush = (fun ~fd:_ -> ())
    }
  in
  let environment =
    { Host_calls.board_environment with
      getenv =
        Array.to_list (Unix.environment ())
        |> List.filter_map ~f:(fun kv -> String.lsplit2 ~on:'=' kv)
    }
  in
  Net_udp.init ();
  let calls = ref 0 in
  let rec loop () =
    match String.split (receive ()) ~on:' ' with
    | [ "H"; pc; accu; sp; heap; reserved; globals; collections ] ->
      let pc = Int.of_string pc
      and accu = Int.of_string accu
      and sp = Int.of_string sp
      and heap = Int.of_string heap in
      Int.incr calls;
      let name =
        Option.value (List.Assoc.find image.primitive_at pc ~equal:Int.equal) ~default:"?"
      in
      Stdio.eprintf "[hc %d] %s pc=%d accu=%#x sp=%d heap=%d\n%!" !calls name pc accu sp heap;
      let result, heap =
        Host_calls.handle ~collections:(Int.of_string collections) ~environment ~system ~image ~memory
          ~output
          ~globals:(Int.of_string globals) ~pc ~accu ~sp ~heap
          ~reserved:(Int.of_string reserved) ()
      in
      let v x = x land Layout.mask32 in
      (match result with
       | Exit code ->
         Stdio.printf "[sim] exit %d after %d host calls\n%!" code !calls;
         send "Q"
       | Return r -> send "C %d %d" (v r) heap; loop ()
       | Raise e -> send "R %d %d" (v e) heap; loop ()
       | Retry words -> send "T %d %d" (v words) heap; loop ()
       | Set_globals g ->
         send "G %d" (v g);
         send "C %d %d" (v Layout.val_unit) heap;
         loop ())
    | "X" :: why -> Stdio.printf "[sim] %s after %d host calls\n%!" (String.concat ~sep:" " why) !calls
    | l -> failwith (String.concat ~sep:" " l)
  in
  loop ()
;;
