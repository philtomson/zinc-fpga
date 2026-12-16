(* main.exe PROG.byte: run PROG on the board, answering its host calls with the
   AE350's int32 host-call code (../calls.ml) from the PC. *)

open Zinc_isa
open Zinc_host

let () =
  let byte = Sys.argv.(1) in
  Link_io.trace := Sys.getenv_opt "HOST32_TRACE" <> None;
  Serial.with_board (fun link timeout ->
    Link_io.attach link timeout;
    let rec connect n =
      if Protocol.ping link then ()
      else if n = 0 then failwith "board didn't answer ping"
      else (link.Protocol.resync (); connect (n - 1))
    in
    link.Protocol.resync ();
    connect 4;
    let image = Image.create ~layout:Layout.ddr (Bytecode_exe.read byte) in
    let buffer = Buffer.create 65536 in
    let capture =
      { Protocol.send = Buffer.add_string buffer
      ; receive = (fun _ -> failwith "no board")
      ; resync = (fun () -> ())
      }
    in
    capture.Protocol.send Protocol.reset_core;
    Protocol.load capture image;
    capture.Protocol.send Protocol.go;
    let nargs pc =
      match Opcode.of_int image.Image.code.(pc) with
      | Some Opcode.C_CALL1 -> 1 | Some C_CALL2 -> 2 | Some C_CALL3 -> 3
      | Some C_CALL4 -> 4 | Some C_CALL5 -> 5
      | Some C_CALLN -> image.Image.code.(pc + 1)
      | _ -> failwith "not a C_CALL"
    in
    let prims = List.map (fun (pc, name) -> pc, nargs pc, name) image.Image.primitive_at @ List.map (fun (pc, name) -> pc, 0, name) (Image.effect_sites image) in
    let section n = Option.value (List.assoc_opt n image.Image.exe.Bytecode_exe.sections) ~default:"" in
    let exe = { Calls.symb = section "SYMB"; crcs = section "CRCS"; prims = image.Image.primitives; code_words = Array.length image.Image.code } in
    Runner.run ~exe ~packets:(Buffer.contents buffer) ~prims ();
    flush stdout;
    0)
  |> exit
