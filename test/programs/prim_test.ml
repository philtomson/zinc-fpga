(* The primitives the core runs itself, with the cases it leaves to the host:
   byte bigarrays (and other kinds), Array.make (and float arrays), and
   atomics. Compare the output with ocamlrun's. *)
open Bigarray

let failed f =
  match f () with
  | () -> "no exception"
  | exception Invalid_argument _ -> "Invalid_argument"

let show_int n = print_int n; print_char ' '

let chars () =
  let a = Array1.create char c_layout 11 in
  Array1.fill a '.';
  for i = 0 to 10 do a.{i} <- Char.chr (97 + i) done;
  a.{5} <- '!';
  for i = 0 to Array1.dim a - 1 do print_char a.{i} done;
  print_newline ();
  print_endline (failed (fun () -> a.{11} <- 'x'));
  print_endline (failed (fun () -> a.{-1} <- 'x'));
  print_endline (failed (fun () -> a.{-20} <- 'x'));
  show_int (Array1.dim a); show_int (Array1.dim (Array1.sub a 2 5)); print_newline ();
  (* a view: stored by the host *)
  let v = Array1.sub a 2 5 in
  v.{0} <- 'V';
  print_char a.{2};
  print_newline ()

let other_kinds () =
  let s = Array1.create int8_signed c_layout 6 in
  Array1.fill s 0;
  for i = 0 to 5 do s.{i} <- i * 50 - 130 done;
  for i = 0 to 5 do show_int s.{i} done;
  print_newline ();
  let w = Array1.create int c_layout 3 in
  w.{0} <- 123456; w.{1} <- -7; w.{2} <- 9;
  for i = 0 to 2 do show_int w.{i} done;
  print_newline ();
  let f = Array1.create char fortran_layout 4 in
  Array1.fill f '-';
  f.{1} <- 'a'; f.{4} <- 'd';
  for i = 1 to 4 do print_char f.{i} done;
  print_newline ();
  print_endline (failed (fun () -> f.{0} <- 'x'))

let arrays () =
  let a = Array.make 5 7 in
  Array.iter show_int a; show_int (Array.length a); print_newline ();
  let s = Array.make 3 "ab" in
  s.(1) <- "cd";
  Array.iter print_string s; print_newline ();
  let p = Array.make 2 (fun x -> x + 1) in
  show_int (p.(1) 41); print_newline ();
  let o = Array.make 3 None in
  show_int (Array.length o);
  show_int (Array.length (Array.make 0 1));
  show_int (Array.length (Array.make 1 'c'));
  print_newline ();
  let f = Array.make 3 1.5 in
  f.(1) <- 2.25;
  print_float (f.(0) +. f.(1) +. f.(2)); print_newline ();
  print_endline (failed (fun () -> ignore (Array.make (-1) 0)))

(* Enough arrays to make the collector run, with a live block as the initial
   value: it moves, and the retried instruction must see where. *)
let collections () =
  let kept = ref [] in
  let shared = ref 1 in
  let bad = ref 0 in
  for i = 1 to 60000 do
    let a = Array.make 1000 shared in
    if a.(0) != shared || a.(999) != shared then incr bad;
    if i mod 10000 = 0 then kept := a :: !kept
  done;
  List.iter (fun a -> if a.(500) != shared then incr bad) !kept;
  show_int !bad; show_int (List.length !kept); print_newline ()

let atomics () =
  let a = Atomic.make 5 and b = Atomic.make "x" in
  Atomic.set a (Atomic.get a + 1);
  show_int (Atomic.get a); print_string (Atomic.get b); print_newline ()

let () =
  chars ();
  other_kinds ();
  arrays ();
  atomics ();
  collections ()
