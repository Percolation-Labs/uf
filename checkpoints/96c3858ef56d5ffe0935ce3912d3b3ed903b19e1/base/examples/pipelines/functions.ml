type payment = { payment_id : string; cents : int }
[@@topic "payments.received"] [@@version 1]

type review = { payment_ref : string; reason : string }
[@@topic "payments.review"] [@@version 1]

(* One input becomes zero or one review events, in one durable job. *)
let%stream flag_large_payments =
  Event_stream.(
    from payment_topic
    |> filter (fun p -> p.cents >= 100_000)
    |> map (fun p -> { payment_ref = p.payment_id; reason = "Large payment" })
    |> publish review_topic)
[@@subscription "review.large-payments"]
[@@scope "review:write"]
[@@description "Flag large payments for review without external effects."]
