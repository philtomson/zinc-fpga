(* The C primitives the core implements in hardware.

   The bytecode refers to C primitives by their index in the executable's PRIM
   section, which differs from program to program. The host's image builder
   renumbers every C_CALL operand into this fixed list ([id]); primitives the
   core doesn't implement get [unsupported], and the core halts on them. *)

open! Base

type t =
  | Ensure_stack_capacity (* the stack is fixed-size: nothing to do *)
  | Fresh_oo_id (* 0, 1, 2, ...: ids for exception constructors and objects *)
  | Bytes_of_string (* a fresh copy of a string *)
  | Array_get (* bounds-checked; float arrays and bad indices go to the host *)
  | Array_unsafe_get
  | Array_get_addr
  | Array_set
  | Array_unsafe_set
  | Array_set_addr
  | Int_compare
  | String_length
  | Bytes_length
  | Hash
  | Compare
  | Equal
  | Notequal
  | Lessthan
  | Lessequal
  | Greaterthan
  | Greaterequal
  | String_compare
  | String_equal
  | String_notequal
  | String_lessthan
  | String_lessequal
  | String_greaterthan
  | String_greaterequal
  | Set_oo_id (* an object's id field, from the same counter *)
  | String_get (* bounds-checked; out of range goes to the host, which raises *)
  | Bytes_get
  | Bytes_set
  | String_of_bytes (* a copy, like Bytes_of_string *)
  | Create_bytes (* uninitialised; a negative length goes to the host *)
  | Blit_string (* byte by byte, backwards if the copy overlaps upwards *)
  | Blit_bytes
  | Atomic_load_field (* a field of a block *)
  | Ba_dim_1
  | Ba_set_1 (* byte elements, C layout; the rest go to the host *)
  | Ba_unsafe_set_1
  | Array_make (* float arrays, empty ones and bad lengths go to the host *)
  | Make_vect
  (* Cstruct's copies and fill, on plain bigarrays; views go to the host. *)
  | Blit_bigstring_to_bigstring
  | Blit_string_to_bigstring
  | Blit_bigstring_to_string
  | Fill_bigstring
  (* Numbers in buffers. Views of bigarrays go to the host. *)
  | Bswap16
  | Int32_bswap
  | Int64_bswap
  | Nativeint_bswap
  | Ba_get_1 (* char and uint8 elements *)
  | Ba_unsafe_get_1
  | Ba_get16 (* caml_ba_uint8_get16 and so on *)
  | Ba_get32
  | Ba_get64
  | Ba_set16
  | Ba_set32
  | Ba_set64
  (* The same on bytes and strings. *)
  | Bytes_get16
  | Bytes_get32
  | Bytes_get64
  | String_get16
  | String_get32
  | String_get64
  | Bytes_set16
  | Bytes_set32
  | Bytes_set64
  (* Recursive values ([let rec]), and new bigarrays of bytes. *)
  | Alloc_dummy
  | Update_dummy
  | Ba_create
[@@deriving compare, enumerate, equal, sexp_of]

let name = function
  | Ensure_stack_capacity -> "caml_ensure_stack_capacity"
  | Fresh_oo_id -> "caml_fresh_oo_id"
  | Bytes_of_string -> "caml_bytes_of_string"
  | Array_get -> "caml_array_get"
  | Array_unsafe_get -> "caml_array_unsafe_get"
  | Array_get_addr -> "caml_array_get_addr"
  | Array_set -> "caml_array_set"
  | Array_unsafe_set -> "caml_array_unsafe_set"
  | Array_set_addr -> "caml_array_set_addr"
  | Int_compare -> "caml_int_compare"
  | String_length -> "caml_ml_string_length"
  | Bytes_length -> "caml_ml_bytes_length"
  | Hash -> "caml_hash"
  | Compare -> "caml_compare"
  | Equal -> "caml_equal"
  | Notequal -> "caml_notequal"
  | Lessthan -> "caml_lessthan"
  | Lessequal -> "caml_lessequal"
  | Greaterthan -> "caml_greaterthan"
  | Greaterequal -> "caml_greaterequal"
  | String_compare -> "caml_string_compare"
  | String_equal -> "caml_string_equal"
  | String_notequal -> "caml_string_notequal"
  | String_lessthan -> "caml_string_lessthan"
  | String_lessequal -> "caml_string_lessequal"
  | String_greaterthan -> "caml_string_greaterthan"
  | String_greaterequal -> "caml_string_greaterequal"
  | Set_oo_id -> "caml_set_oo_id"
  | String_get -> "caml_string_get"
  | Bytes_get -> "caml_bytes_get"
  | Bytes_set -> "caml_bytes_set"
  | String_of_bytes -> "caml_string_of_bytes"
  | Create_bytes -> "caml_create_bytes"
  | Blit_string -> "caml_blit_string"
  | Blit_bytes -> "caml_blit_bytes"
  | Atomic_load_field -> "caml_atomic_load_field"
  | Ba_dim_1 -> "caml_ba_dim_1"
  | Ba_set_1 -> "caml_ba_set_1"
  | Ba_unsafe_set_1 -> "caml_ba_unsafe_set_1"
  | Array_make -> "caml_array_make"
  | Make_vect -> "caml_make_vect"
  | Blit_bigstring_to_bigstring -> "caml_blit_bigstring_to_bigstring"
  | Blit_string_to_bigstring -> "caml_blit_string_to_bigstring"
  | Blit_bigstring_to_string -> "caml_blit_bigstring_to_string"
  | Fill_bigstring -> "caml_fill_bigstring"
  | Bswap16 -> "caml_bswap16"
  | Int32_bswap -> "caml_int32_bswap"
  | Int64_bswap -> "caml_int64_bswap"
  | Nativeint_bswap -> "caml_nativeint_bswap"
  | Ba_get_1 -> "caml_ba_get_1"
  | Ba_unsafe_get_1 -> "caml_ba_unsafe_get_1"
  | Ba_get16 -> "caml_ba_uint8_get16"
  | Ba_get32 -> "caml_ba_uint8_get32"
  | Ba_get64 -> "caml_ba_uint8_get64"
  | Ba_set16 -> "caml_ba_uint8_set16"
  | Ba_set32 -> "caml_ba_uint8_set32"
  | Ba_set64 -> "caml_ba_uint8_set64"
  | Bytes_get16 -> "caml_bytes_get16"
  | Bytes_get32 -> "caml_bytes_get32"
  | Bytes_get64 -> "caml_bytes_get64"
  | String_get16 -> "caml_string_get16"
  | String_get32 -> "caml_string_get32"
  | String_get64 -> "caml_string_get64"
  | Bytes_set16 -> "caml_bytes_set16"
  | Bytes_set32 -> "caml_bytes_set32"
  | Bytes_set64 -> "caml_bytes_set64"
  | Alloc_dummy -> "caml_alloc_dummy"
  | Update_dummy -> "caml_update_dummy"
  | Ba_create -> "caml_ba_create"
;;

let id t = Option.value_exn (List.findi all ~f:(fun _ p -> equal p t)) |> fst

(* Boxed integer operations (caml_int32_add, caml_int64_shift_left, ...),
   in hardware too. Their ids are a block of 32 per kind from [boxed_base],
   so that the core decodes kind and operation with shifts. *)
module Boxed = struct
  type kind =
    | Int32
    | Int64
    | Nativeint
  [@@deriving compare, enumerate, equal, sexp_of]

  type op =
    | Add
    | Sub
    | Mul
    | Div
    | Mod
    | And
    | Or
    | Xor
    | Shift_left
    | Shift_right
    | Shift_right_unsigned
    | Neg
    | Of_int (* tagged int in *)
    | To_int (* tagged int out *)
    | Compare (* tagged int out *)
    | Of_int32 (* an int32 in *)
    | To_int32 (* an int32 out *)
    | Of_nativeint
    | To_nativeint
  [@@deriving compare, enumerate, equal, sexp_of]

  let kind_index = function
    | Int32 -> 0
    | Int64 -> 1
    | Nativeint -> 2
  ;;

  let op_index op = Option.value_exn (List.findi all_of_op ~f:(fun _ o -> equal_op o op)) |> fst

  let kind_name = function
    | Int32 -> "int32"
    | Int64 -> "int64"
    | Nativeint -> "nativeint"
  ;;

  let op_name = function
    | Add -> "add"
    | Sub -> "sub"
    | Mul -> "mul"
    | Div -> "div"
    | Mod -> "mod"
    | And -> "and"
    | Or -> "or"
    | Xor -> "xor"
    | Shift_left -> "shift_left"
    | Shift_right -> "shift_right"
    | Shift_right_unsigned -> "shift_right_unsigned"
    | Neg -> "neg"
    | Of_int -> "of_int"
    | To_int -> "to_int"
    | Compare -> "compare"
    | Of_int32 -> "of_int32"
    | To_int32 -> "to_int32"
    | Of_nativeint -> "of_nativeint"
    | To_nativeint -> "to_nativeint"
  ;;

  let name kind op = "caml_" ^ kind_name kind ^ "_" ^ op_name op
  let base = 256
  let id kind op = base + (32 * kind_index kind) + op_index op

  (* Operands: how many, and whether the first is a tagged int, an int32 or
     a nativeint rather than this kind; whether the second is a tagged int
     (a shift count). *)
  let arity = function
    | Add | Sub | Mul | Div | Mod | And | Or | Xor | Shift_left | Shift_right
    | Shift_right_unsigned | Compare -> 2
    | Neg | Of_int | To_int | Of_int32 | To_int32 | Of_nativeint | To_nativeint -> 1
  ;;

  let all = List.concat_map all_of_kind ~f:(fun k -> List.map all_of_op ~f:(fun o -> k, o))

  let of_name n =
    List.find all ~f:(fun (k, o) -> String.equal (name k o) n)
    (* Only the conversions that exist. *)
    |> Option.filter ~f:(fun (k, o) ->
      match k, o with
      | Int32, (Of_int32 | To_int32) -> false
      | Nativeint, (Of_nativeint | To_nativeint) -> false
      | Int32, (Of_nativeint | To_nativeint) -> false
      | _ -> true)
  ;;
end

(* The id the core knows a primitive by, if it implements it. *)
let id_of_name n =
  match List.find all ~f:(fun p -> String.equal (name p) n) with
  | Some p -> Some (id p)
  | None -> Option.map (Boxed.of_name n) ~f:(fun (k, o) -> Boxed.id k o)
;;

let unsupported = 0xFFFF
