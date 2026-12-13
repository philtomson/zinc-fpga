(* The toplevel that runs on the board: OCaml's own, with its input and
   output changed to make fewer calls to the host. On the board every
   channel operation is one, and costs at least a round trip over the serial
   line.

   Built by tools/build-toplevel.sh. *)

(* Input a line at a time: the standard function calls [input_char] for each
   character. *)
let pending = ref ""

let read_line_at_once prompt buffer len =
  print_string prompt;
  flush stdout;
  match if !pending = "" then pending := input_line stdin ^ "\n" with
  | () ->
    let n = min len (String.length !pending) in
    Bytes.blit_string !pending 0 buffer 0 n;
    (* Error messages quote the phrase from here. *)
    Buffer.add_string Topcommon.phrase_buffer (String.sub !pending 0 n);
    pending := String.sub !pending n (String.length !pending - n);
    n, false
  | exception End_of_file -> 0, true

(* Results in one write: the printer writes "val", "x", ":" and so on
   separately. Only the toplevel's own answers go this way, so what a program
   prints stays in order with them. *)
let print_in_one_piece print ppf phrase =
  if ppf != Format.std_formatter
  then print ppf phrase
  else (
    Format.pp_print_flush ppf ();
    let text = Buffer.create 256 in
    let whole = Format.formatter_of_buffer text in
    Format.pp_set_margin whole (Format.pp_get_margin ppf ());
    print whole phrase;
    Format.pp_print_flush whole ();
    print_string (Buffer.contents text))

let () =
  Toploop.read_interactive_input := read_line_at_once;
  Toploop.print_out_phrase := print_in_one_piece !Toploop.print_out_phrase;
  Stdlib.exit (Topmain.main ())
