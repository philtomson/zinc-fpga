(* [Always.compile], with flat multiplexers.

   Hardcaml makes a chain of 2:1 multiplexers for each variable, one stage for
   every [if] or [switch] branch that assigns it. In the core that is thousands
   of stages of 32 bits, most choosing between values that other stages choose
   too. Here each variable is instead one AND-OR selection with every distinct
   value once, under the OR of the conditions that assign it. The meaning is
   the same: a later statement overrides an earlier one, and in a [switch] the
   first matching case wins. *)
open! Base
open Hardcaml
open Signal

(* Off: [compile] is [Always.compile]. *)
let enabled = ref true

(* The OR of many bits, as a balanced tree. *)
let any = function
  | [] -> gnd
  | bits -> tree ~arity:4 ~f:(reduce ~f:( |: )) bits
;;

let uid_string (s : Signal.t) = Sexp.to_string [%sexp (Signal.uid s : Signal.Uid.t)]

(* A name for what a signal computes, so that two copies of [pc + 2] count as
   one value. It looks through operators down to wires and registers. *)
let rec key cache (s : Signal.t) =
  let id s = uid_string s in
  match Hashtbl.find cache (id s) with
  | Some k -> k
  | None ->
    let k =
      let sub = key cache in
      let open Signal.Type in
      match s with
      | Const { constant; _ } -> "c" ^ Bits.to_bstr constant
      | Op2 { op; arg_a; arg_b; _ } ->
        String.concat
          [ "("; Sexp.to_string [%sexp (op : signal_op)]; " "; sub arg_a; " "; sub arg_b; ")" ]
      | Not { arg; _ } -> "(~ " ^ sub arg ^ ")"
      | Select { arg; high; low; _ } ->
        String.concat [ "(s "; sub arg; " "; Int.to_string high; " "; Int.to_string low; ")" ]
      | Cat { args; _ } -> "(@ " ^ String.concat ~sep:" " (List.map args ~f:sub) ^ ")"
      | _ -> "w" ^ id s
    in
    (* Long names are cut off at this signal: still unique, never merged. *)
    let k = if String.length k > 200 then "w" ^ id s else k in
    Hashtbl.set cache ~key:(id s) ~data:k;
    k
;;

let same (a : Always.Variable.t) (b : Always.Variable.t) =
  String.equal (uid_string a.value) (uid_string b.value)
;;

(* The values [statements] assign to [target], each with its condition. The
   conditions exclude one another; where none holds nothing is assigned. *)
let rec values target (statements : Always.t list) =
  List.fold statements ~init:[] ~f:(fun earlier statement ->
    let under condition l = List.map l ~f:(fun (c, v) -> condition &: c, v) in
    let later =
      match statement with
      | Assign (v, d) -> if same v target then [ vdd, d ] else []
      | If (s, t, f) ->
        let s = reduce ~f:( |: ) (bits_msb s) in
        under s (values target t) @ under (~:s) (values target f)
      | Switch (sel, cases) ->
        (* Cases with distinct constants exclude one another already. *)
        let distinct =
          List.for_all cases ~f:(fun (m, _) -> Signal.Type.is_const m)
          && not
               (List.contains_dup
                  (List.map cases ~f:(fun (m, _) -> Bits.to_bstr (Signal.to_constant m
                                                                  |> Bits.of_constant)))
                  ~compare:String.compare)
        in
        List.folding_map cases ~init:gnd ~f:(fun matched (m, case) ->
          match values target case with
          | [] when distinct -> matched, []
          | assigned ->
            let here = sel ==: m in
            if distinct
            then matched, under here assigned
            else matched |: here, under (here &: ~:matched) assigned)
        |> List.concat
    in
    match later with
    | [] -> earlier
    | _ when List.is_empty earlier -> later
    | _ -> under (~:(any (List.map later ~f:fst))) earlier @ later)
;;

let compile (statements : Always.t list) =
  let targets = Hashtbl.create (module String) in
  let order = Queue.create () in
  let rec find (statement : Always.t) =
    match statement with
    | Assign (v, _) ->
      let id = uid_string v.value in
      if not (Hashtbl.mem targets id)
      then (
        Hashtbl.set targets ~key:id ~data:v;
        Queue.enqueue order v)
    | If (_, t, f) ->
      List.iter t ~f:find;
      List.iter f ~f:find
    | Switch (_, cases) -> List.iter cases ~f:(fun (_, c) -> List.iter c ~f:find)
  in
  List.iter statements ~f:find;
  let cache = Hashtbl.create (module String) in
  let flat =
    List.map (Queue.to_list order) ~f:(fun target ->
      let by_value = Hashtbl.create (module String) in
      let distinct = Queue.create () in
      List.iter (values target statements) ~f:(fun (condition, value) ->
        let k = key cache value in
        match Hashtbl.find by_value k with
        | Some (v, conditions) -> Hashtbl.set by_value ~key:k ~data:(v, condition :: conditions)
        | None ->
          Queue.enqueue distinct k;
          Hashtbl.set by_value ~key:k ~data:(value, [ condition ]));
      let arms =
        List.map (Queue.to_list distinct) ~f:(fun k ->
          let value, conditions = Hashtbl.find_exn by_value k in
          any conditions, value)
      in
      (* Where nothing is assigned the variable keeps its default, as ever. *)
      let assigned = any (List.map arms ~f:fst) in
      let value =
        match arms with
        | [ (_, value) ] -> value
        | _ ->
          tree
            ~arity:4
            ~f:(reduce ~f:( |: ))
            (List.map arms ~f:(fun (condition, value) ->
               repeat condition (width value) &: value))
      in
      Always.when_ assigned [ Always.( <-- ) target value ])
  in
  Always.compile flat
;;

let compile statements =
  if !enabled then compile statements else Always.compile statements
;;
