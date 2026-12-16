(* zinc.exe on the AE350: a prompt on the console that loads bytecode executables from the
   file system (the bundle's /bin, or RAM files) onto the machine and answers their host calls. *)

let say = Calls.write_out

let read_file path =
  match Calls.f_open path [ 0 ] with
  | Error _ -> None
  | Ok fd ->
    let b = Buffer.create 65536 in
    let rec go () = match Calls.f_read fd 65536 with "" -> () | s -> Buffer.add_string b s; go () in
    go ();
    Calls.f_close fd;
    Some (Buffer.contents b)

let resolve name =
  if String.contains name '/' then [ name ] else [ name; "/bin/" ^ name; "/bin/" ^ name ^ ".byte" ]

let run_program name =
  let rec first = function
    | [] -> say (name ^ ": no such program\n")
    | p :: rest ->
      (match read_file p with
       | None -> first rest
       | Some exe ->
         say (Printf.sprintf "loading %s (%d bytes)\n" p (String.length exe));
         (match Loader.load exe with
          | prims ->
            let code = Runner.serve ~prims () in
            say (Printf.sprintf "[exit %d]\n" code)
          | exception Calls.Intern_error m -> say ("load: " ^ m ^ "\n")
          | exception Failure m -> say ("load: " ^ m ^ "\n")))
  in
  first (resolve name)

let () =
  Link_io.fs_table := Bundle.files;
  Runner.start ();
  say "zinc on the AE350: run NAME, ls [DIR], help, quit\n";
  let st = { Calls.buf = ""; pos = 0; offset = 0; eof = false } in
  let rec loop () =
    say "zinc> ";
    let line = Calls.console_line st in
    if st.Calls.eof then ()
    else begin
      (match String.split_on_char ' ' (String.trim line) |> List.filter (fun w -> w <> "") with
       | [] -> ()
       | [ "quit" ] | [ "exit" ] -> st.Calls.eof <- true
       | [ "help" ] -> say "run NAME  load /bin/NAME(.byte) or a path and run it\nls [DIR]  list files\nquit\n"
       | "ls" :: rest ->
         let dir = match rest with d :: _ -> d | [] -> "/bin" in
         List.iter (fun n -> say (n ^ "\n")) (Calls.f_read_dir dir)
       | "run" :: name :: _ -> run_program name
       | w :: _ -> say (w ^ ": unknown command (try help)\n"));
      if not st.Calls.eof then loop ()
    end in
  loop ();
  Link_io.select 0
