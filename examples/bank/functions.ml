type request = { amount : int }
type receipt = { doubled : int }

let%universal double : request -> (receipt, string) result =
 fun q ->
  if q.amount < 0 || q.amount > max_int / 2 then Error "Invalid amount"
  else Ok { doubled = q.amount * 2 }
[@@description "Double a whole number of credits."]
[@@scope "quote:read"]
