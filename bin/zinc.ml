(* zinc: run OCaml bytecode on the ZINC core on the Nexys A7.

     zinc run prog.byte [--global N]...
     zinc ping

   The board's UART is reached by running a command that copies stdin to the
   serial port and the serial port to stdout: by default
   'socat - /dev/ttyUSB1,raw,echo=0,ispeed=2000000,ospeed=2000000' for a board plugged into this
   machine; set ZINC_SERIAL to override it (tools/zinc-pi.sh does, running
   zinc on the Raspberry Pi the board is plugged into).

   ZINC_DEBUG=1 logs every host call; ZINC_PROFILE=1 reports where the time
   went. *)

open! Base
open Zinc_isa
open Zinc_host

let with_board = Serial.with_board

(* The first ping can be lost if the board was mid-packet (the board drops
   partial packets after a pause), or answered by what an earlier, killed run
   left in the pipe: its pending await reply is 54 bytes, so the ping reads
   the wrong four bytes. Throw away what is in flight, and try again. *)
let connect link =
  let rec attempt n =
    if Protocol.ping link
    then ()
    else if n = 0
    then failwith "board didn't answer ping (is the board bitstream loaded?)"
    else (
      link.resync ();
      attempt (n - 1))
  in
  attempt 4
;;

(* The host's file system for the program. ZINC_PATH_MAP=FROM=TO rewrites
   paths starting with FROM (e.g. where the toplevel was built to find its
   standard library) to start with TO instead. *)
let unix_system () =
  let map_path =
    match Option.bind (Sys.getenv "ZINC_PATH_MAP") ~f:(String.lsplit2 ~on:'=') with
    | None -> Fn.id
    | Some (from, into) ->
      fun p ->
        (match String.chop_prefix p ~prefix:from with
         | Some rest -> into ^ rest
         | None -> p)
  in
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
        | exception Unix.Unix_error (e, _, _) -> Error (path ^ ": " ^ Unix.error_message e))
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

(* Exit statuses for what the core can't do yet (the program's own statuses
   and 2 for an uncaught exception pass through unchanged). *)
module Exit_status = struct
  let unimplemented_opcode = 120
  let unsupported_primitive = 121
end

(* ZINC_DEBUG=1: log every host call. *)
(* An environment variable that is set and not empty (zinc-pi.sh passes them
   all through, empty if unset). *)
let flag name =
  match Sys.getenv name with
  | None | Some "" -> false
  | Some _ -> true
;;

let debug = flag "ZINC_DEBUG"

let run byte globals =
  with_board (fun link timeout ->
    connect link;
    (* A DRAM board has the big layout, and its memory needs initialising
       once after power-on (or after loading its bitstream). The Tang
       DDR3 board's bridge does it itself and asserts dram_ready when
       done, so poll briefly first; the Nexys DDR2 board needs the
       host-side initialisation below. *)
    let board = Protocol.status link in
    let layout = if board.has_dram then Layout.ddr else Layout.bram in
    if board.has_dram && not board.dram_ready
    then (
      let rec poll n =
        if n <= 0 || (Protocol.status link).dram_ready
        then ()
        else (Unix.sleepf 0.2; poll (n - 1))
      in
      poll 25;
      if not (Protocol.status link).dram_ready
      then (
      Stdio.eprintf "[zinc] initialising the DDR2\n%!";
        Ddr_init.run ~verbose:false ~sleep_ms:(fun n -> Unix.sleepf (Float.of_int n /. 1000.)) link));
    let image = Image.create ~layout (Bytecode_exe.read byte) in
    link.send Protocol.reset_core;
    let t0 = Unix.gettimeofday () in
    Protocol.load link image;
    (* Everything just sent has to cross the serial line before the board can
       answer: allow for it (9 bytes per word, 10 bits per byte). *)
    let words = Array.length image.code + List.length image.data in
    timeout := 5.0 +. (Float.of_int (words * 9 * 10) /. 2_000_000.);
    if not (Protocol.ping link) then failwith "board didn't answer after loading";
    timeout := 5.0;
    (* Program output goes straight to our stdout and stderr. *)
    let output =
      { Host_calls.write =
          (fun ~fd s -> Stdio.Out_channel.output_string (if fd = 2 then Stdio.stderr else Stdio.stdout) s)
      ; flush = (fun ~fd -> Stdio.Out_channel.flush (if fd = 2 then Stdio.stderr else Stdio.stdout))
      }
    in

    let host_calls = ref 0 in
    (* ZINC_PROFILE=1: where the time goes, by primitive. *)
    let profile = Hashtbl.create (module String) in
    let core_time = ref 0. in
    let core_cycles = ref 0 in
    let last_cycles = ref 0 in
    let resumed = ref (Unix.gettimeofday ()) in
    let profile_core dt = core_time := !core_time +. dt in
    let profile_call name dt bytes =
      Hashtbl.update profile name ~f:(function
        | None -> 1, dt, bytes
        | Some (n, t, b) -> n + 1, t +. dt, b + bytes)
    in
    let system = unix_system () in
    (* The program sees our environment variables (OCAMLLIB, say). *)
    let environment =
      { Host_calls.board_environment with
        getenv =
          Array.to_list (Unix.environment ())
          |> List.filter_map ~f:(String.lsplit2 ~on:'=')
      }
    in
    Host_calls.State.reset ();
    Net_udp.init ();
    link.send (Protocol.go ^ Protocol.await_packet);
    (* Run until the core stops, or the program calls exit. *)
    let rec next () =
      let s, stack = Protocol.receive_await link in
      wait s stack
    (* Each answer goes with the next await. *)
    and resume packet =
      link.send (packet ^ Protocol.await_packet);
      next ()
    and wait (s : Protocol.status) stack =
      core_cycles := !core_cycles + ((s.cycles - !last_cycles) land 0xFFFF_FFFF);
      last_cycles := s.cycles;
      if s.host_call
      then (
        Int.incr host_calls;
        (* A fresh cache for each call: the core changes memory in between. *)
        let host_memory =
          Protocol.cached_memory
            ~known:(List.init 4 ~f:(fun n -> s.sp + n, stack.(n)))
            ~layout:image.layout
            link
        in
        let call_start = Unix.gettimeofday () in
        let sent_before = !Serial.bytes_sent in
        profile_core (call_start -. !resumed);
        if debug
        then
          Stdio.eprintf
            "[zinc] host call %s at pc %d: accu %#x sp %d heap %d reserved %d\n%!"
            (Option.value
               (List.Assoc.find image.primitive_at s.pc ~equal:Int.equal)
               ~default:"?")
            s.pc
            s.accu
            s.sp
            s.heap
            s.host_reserved;
        let memory =
          { Host_calls.read_word = host_memory.read_word
          ; write_word = host_memory.write_word
          ; write_code = host_memory.write_code
          }
        in
        let result, heap =
          try
          Host_calls.handle
            ~environment
            ~system
            ~collections:s.collections
            ~image
            ~memory
            ~output
            ~globals:s.globals
            ~pc:s.pc
            ~accu:s.accu
            ~sp:s.sp
            ~heap:s.heap
            ~reserved:s.host_reserved
            ()
          with
          | Failure msg ->
            Stdio.eprintf
              "[zinc] host call failed: %s\n%s\n"
              msg
              (Sexp.to_string_hum [%sexp (s : Protocol.status)]);
            raise (Failure msg)
        in
        host_memory.flush ();
        profile_call
          (Option.value (Host_calls.primitive_name image s.pc) ~default:"?")
          (Unix.gettimeofday () -. call_start)
          (!Serial.bytes_sent - sent_before);
        resumed := Unix.gettimeofday ();
        match result with
        | Return result -> resume (Protocol.host_continue ~result ~heap)
        | Raise exn -> resume (Protocol.host_raise ~exn ~heap)
        | Retry words -> resume (Protocol.host_retry ~words)
        | Set_globals globals ->
          resume
            (Protocol.set_globals globals
             ^ Protocol.host_continue ~result:Zinc_isa.Layout.val_unit ~heap)
        | Exit code -> s, Some code)
      else if s.running
      then resume ""
      else s, None
    in
    let finish s exit_code =
      Stdio.Out_channel.flush Stdio.stdout;
      let t1 = Unix.gettimeofday () in
      Stdio.eprintf
        "[zinc] loaded %d words and ran in %.2fs with %d host calls\n"
        words
        (t1 -. t0)
        !host_calls;
      (* Exit statuses: the program's own, 2 for an uncaught exception or
         out of memory (as ocamlrun), and ours for things the core can't
         do yet. *)
      let status =
        match exit_code with
        | Some code ->
          Stdio.eprintf "[zinc] exit %d after %d instructions\n" code s.Protocol.steps;
          code
        | None ->
          if s.out_of_memory
          then (
            Stdio.eprintf "Fatal error: out of memory\n";
            2)
          else if s.uncaught
          then (
            let { Protocol.read_word; write_word; write_code; flush = _ } =
              Protocol.cached_memory ~layout:image.layout link
            in
            let exn =
              Host_calls.format_exception
                ~memory:{ Host_calls.read_word; write_word; write_code }
                ~globals:s.globals
                s.accu
            in
            Stdio.eprintf "Fatal error: exception %s\n" exn;
            2)
          else if s.unimplemented
          then (
            Stdio.eprintf
              "[zinc] stopped at pc %d: opcode %s isn't implemented\n"
              s.pc
              (Option.value_map (Opcode.of_int s.opcode) ~default:"?" ~f:Opcode.to_string);
            Exit_status.unimplemented_opcode)
          else (
            Stdio.eprintf
              "[zinc] halted after %d instructions in %d cycles, %d garbage collections\n"
              s.steps
              s.cycles
              s.collections;
            0)
      in
      let read_word = Protocol.peek link in
      List.iter globals ~f:(fun n ->
        let v = Heap.global ~read_word ~globals:s.globals n in
        Stdio.print_s [%sexp (("global " ^ Int.to_string n) : string), (v : Heap.value)];
        (* Show a top-level integer result on the 7-segment display. *)
        match v with
        | Block { fields = Int r :: _; _ } -> link.send (Protocol.set Display r)
        | _ -> ());
      status
    in
    let report () =
      if flag "ZINC_PROFILE"
      then (
        Stdio.eprintf
          "[zinc] core and waiting: %.1fs, of which running: %.1fs (%d cycles)\n"
          !core_time
          (Float.of_int !core_cycles /. 50e6)
          !core_cycles;
        Stdio.eprintf
          "[zinc] serial: %d bytes sent, %d received\n"
          !Serial.bytes_sent
          !Serial.bytes_received;
        Hashtbl.to_alist profile
        |> List.sort ~compare:(fun (_, (_, a, ba)) (_, (_, b, bb)) ->
          Float.compare (b +. (Float.of_int bb /. 2e5)) (a +. (Float.of_int ba /. 2e5)))
        |> (fun l -> List.take l 15)
        |> List.iter ~f:(fun (name, (n, t, bytes)) ->
          Stdio.eprintf "[zinc] %8.2fs %7d calls %10d bytes sent  %s\n" t n bytes name))
    in
    match next () with
    | s, exit_code ->
      report ();
      finish s exit_code
    | exception Host_calls.Unsupported name ->
      Stdio.Out_channel.flush Stdio.stdout;
      Stdio.eprintf "[zinc] C primitive %s isn't supported\n" name;
      Exit_status.unsupported_primitive)
;;

let ping () =
  with_board (fun link _ ->
    connect link;
    Stdio.print_endline "ZINC")
;;

(* The bytes [run] would send to load PROG.byte (a reset, then the code, data
   and registers) and then start it: for a program that sends them itself,
   such as the AE350's over its byte link (fpga/ae350/rt/linkrun.c). *)
let image byte out =
  let buffer = Buffer.create 65536 in
  let link =
    { Protocol.send = Buffer.add_string buffer
    ; receive = (fun _ -> failwith "no board")
    ; resync = (fun () -> ())
    }
  in
  let image = Image.create ~layout:Layout.ddr (Bytecode_exe.read byte) in
  link.send Protocol.reset_core;
  Protocol.load link image;
  link.send Protocol.go;
  Stdio.Out_channel.write_all out ~data:(Buffer.contents buffer);
  (* Each C call site: its pc, number of arguments and primitive's name, for
     a program that answers the host calls itself. *)
  let nargs pc =
    match Opcode.of_int image.code.(pc) with
    | Some C_CALL1 -> 1
    | Some C_CALL2 -> 2
    | Some C_CALL3 -> 3
    | Some C_CALL4 -> 4
    | Some C_CALL5 -> 5
    | Some C_CALLN -> image.code.(pc + 1)
    | _ -> failwith "not a C_CALL"
  in
  Stdio.Out_channel.write_lines
    (out ^ ".prims")
    (List.map image.primitive_at ~f:(fun (pc, name) -> Printf.sprintf "%d %d %s" pc (nargs pc) name)
     @ List.map (Image.effect_sites image) ~f:(fun (pc, name) -> Printf.sprintf "%d 0 %s" pc name));
  (* What a program that answers calls on the toplevel's behalf also needs: the primitive
     names, in the executable's order, and the marshalled SYMB and CRCS sections. *)
  Stdio.Out_channel.write_lines (out ^ ".primnames") (Array.to_list image.primitives);
  List.iter [ "SYMB"; "CRCS" ] ~f:(fun name ->
    Stdio.Out_channel.write_all
      (out ^ "." ^ name)
      ~data:(Option.value (List.Assoc.find image.exe.sections name ~equal:String.equal) ~default:""));
  Stdio.printf "%d bytes: %d code words, %d data words\n"
    (Buffer.length buffer) (Array.length image.code) (List.length image.data)
;;

let usage () =
  Stdio.eprintf
    "usage:\n\
    \  zinc run PROG.byte [-g N]...   load and run; print global slot N afterwards\n\
    \  zinc ping                      check that the board answers\n\
    \  zinc image PROG.byte OUT       write the packets that load and start it\n";
  Stdlib.exit 2
;;

let () =
  match List.tl_exn (Array.to_list (Sys.get_argv ())) with
  | [ "ping" ] -> ping ()
  | [ "image"; byte; out ] -> image byte out
  | "run" :: byte :: rest ->
    let rec globals = function
      | [] -> []
      | ("-g" | "--global") :: n :: rest -> Int.of_string n :: globals rest
      | _ -> usage ()
    in
    let globals = globals rest in
    Stdlib.exit (run byte globals)
  | _ -> usage ()
;;
