open Policies
[@@@policy standard]

type invoice = { amount : int; paid : int }
type balance = { due : int }
type finding = { overpaid : bool }

module Finance = struct
  [@@@policy reporting]

  let%universal balance : invoice -> (balance, string) result =
   fun q ->
    if q.amount < 0 || q.paid < 0 then Error "Expected nonnegative amounts"
    else Ok { due = max 0 (q.amount - q.paid) }
  [@@description "Calculate outstanding credits on an invoice."]

  let%universal audit : invoice -> (finding, string) result =
   fun q -> Result.map (fun _ -> { overpaid = q.paid > q.amount }) (balance q)
  [@@description "Flag an overpaid invoice."]
  [@@scope "audit:read"]
  [@@timeout 2]
  [@@max_input_bytes 512]
end
