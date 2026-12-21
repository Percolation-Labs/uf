[@@@policy (Policy.security (Security.require ["jobs:run"]))]
type number = { value : int } [@@topic "numbers"] [@@version 1]
type numbers = { values : int list }
type total = { total : int; values : int list }
let%universal double : number -> (number,string) result = fun q -> Ok {value=q.value*2}
[@@description "CPU step"] [@@exposure Internal] [@@queue "cpu"]
let%universal increment : number -> (number,string) result = fun q -> Ok {value=q.value+1}
[@@description "GPU step"] [@@exposure Internal] [@@queue "gpu"]
let%universal reduce : numbers -> (total,string) result =
 fun q -> Ok {total=List.fold_left (+) 0 q.values;values=q.values}
[@@description "GPU reduction"] [@@exposure Internal] [@@queue "gpu"]
let%workflow chain : number -> number Workflow.t = fun q ->
 let* doubled = double q in increment doubled
[@@description "Cross-queue chain"] [@@queue "control"]
let%workflow mapped : numbers -> total Workflow.t = fun q ->
 let* parts = Workflow.map ~concurrency:2 double (List.map (fun value -> {value}) q.values) in
 reduce {values=List.map (fun p -> p.value) parts}
[@@description "Cross-queue map/reduce"] [@@queue "control"]
let%universal scheduled : number -> (number,string) result = fun q -> Ok q
[@@description "Future work"] [@@execution Scheduled] [@@queue "network"]
let%universal held : number -> (number,string) result = fun q -> Ok q
[@@description "Wait for approval"] [@@execution Durable] [@@approval true] [@@queue "cpu"]
let%universal slow : number -> (number,string) result = fun q ->
 (match Sys.getenv_opt "UF_QUEUE_TEST_BLOCK" with None -> () | Some path ->
   Out_channel.with_open_text (path ^ ".started") (fun _ -> ());
   while not (Sys.file_exists path) do Unix.sleepf 0.02 done);
 Ok q
[@@description "Active work"] [@@execution Durable] [@@queue "network"] [@@retry 1] [@@idempotent]
let%universal received : number -> (number,string) result = fun q -> Ok q
[@@description "Topic delivery"] [@@execution Durable] [@@queue "cpu"]
[@@subscribe number_topic] [@@subscription "numbers.receive"]
