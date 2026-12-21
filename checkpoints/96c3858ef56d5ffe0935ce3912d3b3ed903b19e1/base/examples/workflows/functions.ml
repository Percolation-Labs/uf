[@@@policy (Policy.security (Security.require [ "reports:run" ]))]

type batch = { amounts : int list; strict : bool }
type line = { amount : int }
type counted = { count : int }
type summary = { total : int; count : int; rejected : int }

let%universal price : line -> (line, string) result =
 fun item -> if item.amount < 0 then Error "Negative amount" else Ok item
[@@description "Check one amount."]
[@@exposure Internal]
[@@idempotent]
[@@retry 1]

let%universal count_lines : batch -> (counted, string) result =
 fun b -> Ok { count = List.length b.amounts }
[@@description "Count submitted amounts."]
[@@exposure Internal]

let%universal summarise : summary -> (summary, string) result =
 fun s -> if s.total < 0 then Error "Invalid total" else Ok s
[@@description "Validate the reduced result."]
[@@exposure Internal]

let%workflow report : batch -> summary Workflow.t =
 fun b ->
  let items = List.map (fun amount -> { amount }) b.amounts in
  let* priced =
    (if b.strict then
       let* valid = Workflow.map ~concurrency:2 price items in
       Workflow.return (List.map Option.some valid)
     else
       let* results = Workflow.collect ~concurrency:2 price items in
       Workflow.return (List.map Result.to_option results))
  and* submitted = count_lines b in
  let valid = List.filter_map Fun.id priced in
  let add n item =
    if n < 0 || item.amount > max_int - n then -1 else n + item.amount
  in
  let total = List.fold_left add 0 valid in
  let count = submitted.count in
  summarise { total; count; rejected = count - List.length valid }
[@@description "Total accepted amounts and count rejected lines."]
