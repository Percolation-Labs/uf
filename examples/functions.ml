type request = { total : int; people : int }
type receipt = { each : int; remainder : int }

let%universal split : request -> (receipt, string) result =
 fun q ->
  if q.total < 0 || q.people <= 0 then Error "Invalid group or total"
  else Ok { each = q.total / q.people; remainder = q.total mod q.people }
[@@description "Split whole credits evenly and report the remainder."]
[@@scope "quote:read"]
