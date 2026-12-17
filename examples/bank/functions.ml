module Planning = struct
  type request = { amount : int }
  type receipt = { doubled : int }

  let%universal double_credits : request -> (receipt, string) result =
   fun q ->
    if q.amount < 0 || q.amount > max_int / 2 then Error "Invalid amount"
    else Ok { doubled = q.amount * 2 }
  [@@operation_id "double"]
  [@@description "Double a whole number of credits."]
  [@@scope "quote:read"]

  type savings_plan = { target : int; saved : int; monthly : int }
  type projection = { remaining : int; months : int }

  let%universal savings_timeline : savings_plan -> (projection, string) result =
   fun q ->
    if q.target < 0 || q.saved < 0 || q.monthly <= 0 then
      Error "Expected nonnegative balances and positive monthly savings"
    else
      let remaining = max 0 (q.target - q.saved) in
      let months =
        if remaining = 0 then 0 else 1 + ((remaining - 1) / q.monthly)
      in
      Ok { remaining; months }
  [@@description
    "Count monthly deposits needed to reach a savings goal, without interest."]
  [@@scope "planning:read"]
end

module Accounts = struct
  type money = { minor_units : int; currency : string }
  type display = { formatted : string }

  let%universal format_money : money -> (display, string) result =
   fun q ->
    let currency = String.uppercase_ascii (String.trim q.currency) in
    if not (List.mem currency [ "GBP"; "EUR"; "USD" ]) then
      Error "Use GBP, EUR or USD"
    else
      let sign = if q.minor_units < 0 then "-" else "" in
      let major = abs (q.minor_units / 100)
      and minor = abs (q.minor_units mod 100) in
      Ok { formatted = Printf.sprintf "%s %s%d.%02d" currency sign major minor }
  [@@description "Format signed pennies or cents as a GBP, EUR or USD amount."]
  [@@scope "display:read"]
end
