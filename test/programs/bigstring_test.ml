(* Numbers in buffers, which the core reads and writes itself: every size at
   every alignment, and the cases it leaves to the host (out of range, views,
   int8 loads). Compare the output with ocamlrun's. *)
open Bigarray

type buf = (char, int8_unsigned_elt, c_layout) Array1.t

external get16 : buf -> int -> int = "%caml_bigstring_get16"
external get32 : buf -> int -> int32 = "%caml_bigstring_get32"
external get64 : buf -> int -> int64 = "%caml_bigstring_get64"
external set16 : buf -> int -> int -> unit = "%caml_bigstring_set16"
external set32 : buf -> int -> int32 -> unit = "%caml_bigstring_set32"
external set64 : buf -> int -> int64 -> unit = "%caml_bigstring_set64"
external swap16 : int -> int = "%bswap16"
external swap32 : int32 -> int32 = "%bswap_int32"
external swap64 : int64 -> int64 = "%bswap_int64"
external swapn : nativeint -> nativeint = "%bswap_native"

let size = 24

let fresh () : buf =
  let b = Array1.create char c_layout size in
  for i = 0 to size - 1 do b.{i} <- Char.chr (0x80 + i) done;
  b

let dump (b : buf) =
  for i = 0 to Array1.dim b - 1 do Printf.printf "%02x" (Char.code b.{i}) done;
  print_newline ()

let failed f =
  match f () with
  | _ -> print_string "ok "
  | exception Invalid_argument _ -> print_string "Invalid_argument "

let loads (b : buf) =
  for i = 0 to 4 do
    Printf.printf "%d: %04x %08lx %016Lx %02x\n" i (get16 b i) (get32 b i) (get64 b i)
      (Char.code b.{i})
  done

let stores () =
  for i = 0 to 4 do
    let b = fresh () in
    set16 b i 0x1234; dump b;
    set32 b i 0x0A0B0C0Dl; dump b;
    set64 b i 0x1122334455667788L; dump b;
    set16 b i (-1); b.{i + 2} <- 'z'; dump b
  done

let bounds () =
  let b = fresh () in
  List.iter
    (fun i ->
      failed (fun () -> get16 b i);
      failed (fun () -> get32 b i);
      failed (fun () -> get64 b i);
      failed (fun () -> set16 b i 0);
      failed (fun () -> set32 b i 0l);
      failed (fun () -> set64 b i 0L);
      failed (fun () -> b.{i});
      print_newline ())
    [ -1; -40; size - 8; size - 7; size - 4; size - 3; size - 2; size - 1; size; 1000 ];
  dump b;
  let tiny : buf = Array1.create char c_layout 1 in
  failed (fun () -> get16 tiny 0);
  failed (fun () -> get64 tiny 0);
  print_newline ()

let views () =
  let b = fresh () in
  let v = Array1.sub b 3 16 in
  Printf.printf "%04x %08lx %016Lx %c\n" (get16 v 1) (get32 v 1) (get64 v 1) v.{0};
  set16 v 0 0x4142; set32 v 2 0x43444546l; set64 v 6 0x4748494a4b4c4d4eL;
  dump b;
  failed (fun () -> get16 v 15);
  print_newline ();
  let s = Array1.create int8_signed c_layout 3 in
  s.{0} <- -1; s.{1} <- 127; s.{2} <- -128;
  Printf.printf "%d %d %d\n" s.{0} s.{1} s.{2}

let swaps () =
  List.iter (fun x -> Printf.printf "%04x " (swap16 x)) [ 0; 0x1234; 0xff00; -1; 0x123456 ];
  print_newline ();
  Printf.printf "%lx %lx %Lx %nx\n" (swap32 0x01020304l) (swap32 0x800000ffl)
    (swap64 0x0102030405060708L)
    (* the same digits whether a native int is 32 or 64 bits *)
    (Nativeint.shift_right_logical (swapn 0x01020304n) (Nativeint.size - 32))

(* Boxes made until the collector has run several times. *)
let collections () =
  let b = fresh () in
  let bad = ref 0 in
  let a32 = get32 b 1 and a64 = get64 b 3 in
  for _ = 1 to 2_000_000 do
    if get32 b 1 <> a32 || get64 b 3 <> a64 || swap32 (swap32 a32) <> a32
       || swap64 (swap64 a64) <> a64
    then incr bad
  done;
  Printf.printf "bad %d\n" !bad

let () =
  loads (fresh ());
  stores ();
  bounds ();
  views ();
  swaps ();
  collections ()
