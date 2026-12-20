open Policies
[@@@policy standard]

type order = { units : int; price : int }
type total = { amount : int }

let calculate q =
  if q.units <= 0 || q.price < 0 || q.price > max_int / q.units then Error "Invalid order"
  else Ok { amount = q.units * q.price }

(* ANCHOR: tools *)
let%universal quote : order -> (total, string) result = calculate
[@@description "Calculate a quote."]
[@@policy agent_tools]

let%universal audit : order -> (total, string) result = calculate
[@@description "Calculate a quote for an audit."]
[@@policy agent_tools]
[@@scope "audit:read"]

(* ANCHOR_END: tools *)

(* ANCHOR: backend *)
module Backend = struct
  [@@@policy backend]

  let%universal reconcile : order -> (total, string) result = calculate
  [@@description "Reconcile a quote through HTTP or gRPC."]
  [@@policy agent_tools] (* Intersects with backend; cannot restore MCP. *)

  let%universal report : order -> (total, string) result = calculate
  [@@description "Report a quote through HTTP only."]
  [@@policy rest_only]
end
(* ANCHOR_END: backend *)
