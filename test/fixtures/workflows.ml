
type ordered = { values : int list }

let%universal unstable : line -> (line, string) result =
 fun _ -> failwith "private"
[@@description "Always throws."]
[@@exposure Internal]
[@@scope "external:read"]
[@@retry 1]
[@@idempotent]

let%workflow fallback : line -> line Workflow.t =
 fun q ->
   Workflow.recover (unstable q) ~with_:(function
    | Workflow.Exhausted -> price {amount=0}
    | _ -> price q)
[@@description "Recover after retry exhaustion."]

let%workflow ordered : batch -> ordered Workflow.t =
 fun b ->
   let* lines = Workflow.map ~concurrency:2 price (List.map (fun amount -> {amount}) b.amounts) in
   Workflow.return {values=List.map (fun item -> item.amount) lines}
[@@description "Check ordered collection."]

let%workflow diamond : line -> line Workflow.t =
 fun q ->
   let* seed = price q in
   let* a = (let* first = price seed in price {amount=first.amount + 1})
   and* b = price {amount=seed.amount * 2} in
   match a.amount > b.amount with
   | true -> price a
   | false -> price b
[@@description "Unequal branch lengths and a data-dependent join."]

type parcel = { amount : int; workers : string list; pids : int list }
type gathered = { items : parcel list }
type distributed_result = { total : int; items : parcel list; reducer : string; reducer_pid : int }

let worker_name () = Option.value (Sys.getenv_opt "UF_TEST_WORKER") ~default:"unlabelled"

let%universal stamp : parcel -> (parcel, string) result =
 fun p ->
   (match Sys.getenv_opt "UF_TEST_BARRIER" with
    | None -> ()
    | Some dir ->
        let out = open_out (Filename.concat dir (worker_name ())) in
        output_string out (string_of_int (Unix.getpid ())); close_out out;
        let until = Unix.gettimeofday () +. 15. in
        while not (Sys.file_exists (Filename.concat dir "release")) do
          if Unix.gettimeofday () > until then failwith "barrier timed out";
          Unix.sleepf 0.02
        done);
   Ok {amount=p.amount + 1; workers=p.workers @ [worker_name ()]; pids=p.pids @ [Unix.getpid ()]}
[@@description "Record the process executing this task; test-only barrier."]
[@@exposure Internal]

let%universal reduce_parts : gathered -> (distributed_result, string) result =
 fun g -> Ok {total=List.fold_left (fun sum p -> sum + p.amount) 0 g.items;
              items=g.items; reducer=worker_name (); reducer_pid=Unix.getpid ()}
[@@description "Reduce the ordered map results."]
[@@exposure Internal]

let%workflow distributed_chain : parcel -> parcel Workflow.t =
 fun p ->
   let* first = stamp p in
   let* second = stamp first in
   stamp second
[@@description "Chain three persisted tasks across worker processes."]

let%workflow distributed_map : batch -> distributed_result Workflow.t =
 fun b ->
   let* items = Workflow.map ~concurrency:2 stamp
     (List.map (fun amount -> {amount;workers=[];pids=[]}) b.amounts) in
   reduce_parts {items}
[@@description "Map across workers and reduce after all results are recorded."]
