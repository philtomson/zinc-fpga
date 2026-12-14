(* Recursive values (caml_alloc_dummy and caml_update_dummy) and new
   bigarrays of bytes (caml_ba_create), which the core makes itself, with the
   cases it leaves to the host, and enough of them to make the collector run.
   Compare the output with ocamlrun's. *)
open Bigarray

type node =
  { name : string
  ; mutable hits : int
  ; next : node
  ; f : int -> int
  }

type pair = P of int * pair lazy_t * pair

(* [let rec] of data, built inside a function so it is not a constant. *)
let ring k =
  let rec a = { name = "a" ^ string_of_int k; hits = k; next = b; f = (fun n -> n + k) }
  and b = { name = "b"; hits = k + 1; next = c; f = (fun n -> n * k) }
  and c = { name = "c"; hits = k + 2; next = a; f = (fun n -> a.f n + b.hits) } in
  a

let ones k =
  let rec l = k :: (k + 1) :: l in
  l

let tagged k =
  let rec p = P (k, lazy p, p) in
  p

let show r =
  Printf.printf "%s %s %s %s %d %d %d %d\n" r.name r.next.name r.next.next.name
    r.next.next.next.name r.hits (r.next.next.next == r |> Bool.to_int) (r.f 3)
    (r.next.next.f 4)

let () =
  show (ring 5);
  (match ones 7 with
  | a :: b :: c :: d :: _ -> Printf.printf "%d %d %d %d\n" a b c d
  | _ -> print_endline "short");
  (match tagged 9 with
  | P (k, l, P (k', _, _)) ->
    let (P (k'', _, _)) = Lazy.force l in
    Printf.printf "%d %d %d\n" k k' k'');
  (* Lengths around a word, and kinds the core leaves to the host. *)
  List.iter
    (fun n ->
      let c = Array1.create char c_layout n in
      let u = Array1.create int8_unsigned c_layout n in
      let s = Array1.create int8_signed c_layout n in
      Array1.fill c 'x';
      for i = 0 to n - 1 do
        u.{i} <- i * 7;
        s.{i} <- i * 7
      done;
      let sum a = List.fold_left ( + ) 0 (List.init n (fun i -> a.{i})) in
      Printf.printf "%d:%d %d %d %d %d %s;" n (Array1.dim c) (Array1.dim u) (Array1.dim s)
        (sum u) (sum s)
        (String.init (min n 8) (fun i -> c.{i})))
    [ 0; 1; 3; 4; 5; 8; 4097 ];
  print_newline ();
  let w = Array1.create int32 c_layout 3 in
  w.{2} <- 77l;
  let f = Array1.create char fortran_layout 4 in
  f.{4} <- 'z';
  Printf.printf "%ld %c %d\n" w.{2} f.{4} (Array1.dim f);
  (try ignore (Array1.create char c_layout (-1)) with Invalid_argument _ -> print_endline "negative");
  let kept = ring 1 and buf = Array1.create char c_layout 6 in
  Array1.fill buf 'k';
  let bad = ref 0 in
  for i = 1 to 60_000 do
    let r = ring (i land 15) in
    let a = Array1.create char c_layout (i land 31) in
    if Array1.dim a > 0 then a.{Array1.dim a - 1} <- 'q';
    if r.next.next.next != r || r.next.hits <> (i land 15) + 1 || Array1.dim a <> i land 31
    then incr bad
  done;
  show kept;
  Printf.printf "%s bad %d\n" (String.init 6 (fun i -> buf.{i})) !bad
