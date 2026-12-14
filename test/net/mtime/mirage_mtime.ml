(* The computer's clock, to the millisecond (Zinc_net.time_ms). *)
let elapsed_ns () = Int64.mul (Int64.of_int (Zinc_net.time_ms ())) 1_000_000L
let period_ns () = Some 1_000_000L
