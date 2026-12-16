(* Standard input: lines read from the console until "quit" or end of input. *)

let () =
  print_string "type lines, quit to stop\n";
  let total = ref 0 in
  (try
     while true do
       let line = input_line stdin in
       if line = "quit" then raise Exit;
       total := !total + String.length line;
       print_string (String.uppercase_ascii line);
       print_newline ()
     done
   with Exit | End_of_file -> ());
  print_string "characters: ";
  print_int !total;
  print_newline ();
  (try ignore (open_in "no_such_file") with Sys_error m -> print_string m; print_newline ())
