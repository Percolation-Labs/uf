type order = { units : int; price : int }
type total = { amount : int }
type installment = { number : int; amount : int }

let calculate q =
  if q.units <= 0 || q.price < 0 || q.price > max_int / q.units then Error "Invalid order"
  else Ok { amount = q.units * q.price }

type estimate_error = Invalid_order of string

let calculate_estimate q =
  match calculate q with
  | Ok total -> Ok total
  | Error message -> Error (Invalid_order message)

let%universal quote : order -> (total, string) result Lwt.t =
 fun q -> Lwt.map (fun () -> calculate q) (Lwt.pause ())
[@@description "Calculate a quote asynchronously."]
[@@scope "quote:read"]
[@@agent]

let%universal installments : order -> (installment Seq.t, string) result =
 fun q ->
  if q.units < 1 || q.units > 10000 || q.price < 0 then Error "Invalid installments"
  else Ok (Seq.init q.units (fun i -> { number = i + 1; amount = q.price }))
[@@description "Stream one installment per unit."]
[@@scope "quote:read"]
[@@execution Stream]

let%universal normalize : order -> (order, string) result =
 fun q -> if q.units < 1 then Error "Invalid quantity" else Ok {q with price = max 0 q.price}
[@@description "Clamp a promotional price to zero."]
[@@scope "quote:read"]
[@@exposure Internal]

let%universal estimate : order -> (total, estimate_error) result = calculate_estimate
[@@description "Persist a quote calculation for a worker."]
[@@scope "quote:read"]
[@@execution Durable]
[@@idempotent]
[@@retry 2]

let%universal later : order -> (total, string) result = calculate
[@@description "Calculate a quote at a specified time."]
[@@scope "quote:read"]
[@@execution Scheduled]
[@@exposure Http]

let%universal review : order -> (total, string) result = calculate
[@@description "Approve a promotion, normalize the price and calculate the total."]
[@@scope "quote:read"]
[@@execution Workflow]
[@@steps ["normalize"]]
[@@approval true]
[@@idempotent]
[@@retry 1]
