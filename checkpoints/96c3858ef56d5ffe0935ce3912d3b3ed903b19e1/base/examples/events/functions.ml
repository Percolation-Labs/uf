type payment = { payment_id : string; cents : int }
[@@topic "payments.received"] [@@version 1]

type recorded = { payment_ref : string; amount : int }
[@@topic "payments.recorded"] [@@version 1]

type receipt = { recorded : string }

let%universal record : payment -> (recorded, string) result =
 fun p -> if p.cents < 0 then Error "Negative payment"
          else Ok { payment_ref = p.payment_id; amount = p.cents }
[@@description "Validate a payment and publish its recorded fact on delivery."]
[@@execution Durable] [@@scope "ledger:write"]
[@@subscribe payment_topic] [@@subscription "ledger.record"] [@@emit recorded_topic]

let%universal audit : payment -> (receipt, string) result =
 fun p -> Ok { recorded = p.payment_id }
[@@description "Independently acknowledge the received payment."]
[@@execution Durable] [@@scope "audit:write"]
[@@subscribe payment_topic] [@@subscription "audit.record"]
