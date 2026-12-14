(* The computer's clock, to the millisecond (Zinc_net.now_ms). *)
let elapsed_ns () = Int64.mul (Int64.of_int (Zinc_net.now_ms ())) 1_000_000L
let period_ns () = Some 1_000_000L
