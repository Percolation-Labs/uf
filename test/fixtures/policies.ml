
let%universal staff : invoice -> (balance,string) result = Finance.balance
[@@description "Project default only."]

let reports = Pool.named "reports" ~concurrency:2 ~timeout:4

let wait q =
  let key = string_of_int q.paid in
  Out_channel.with_open_text key (fun _ -> ());
  while not (Sys.file_exists ("done-" ^ key)) do Unix.sleepf 0.01 done;
  Finance.balance q

let%universal hold : invoice -> (balance,string) result = wait
[@@description "Hold a shared slot."]
[@@policy reporting]
[@@pool reports]
[@@security finance]
[@@timeout 1]

let%universal rows : invoice -> (balance Seq.t,string) result =
 fun q -> Ok (Seq.init 1 (fun _ -> Result.get_ok (wait q)))
[@@description "Hold the pool while streaming."]
[@@policy reporting]
[@@pool compute]
[@@execution Stream]

let%universal rest : invoice -> (balance,string) result = Finance.balance
[@@description "REST exposure."]
[@@security Security.require ~exposure:Http ["operator"]]
