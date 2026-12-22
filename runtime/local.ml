open Lwt.Syntax

let print j = print_endline (Yojson.Safe.to_string j)

let finish = function
  | Error msg ->
      prerr_endline (Domain.render msg);
      exit 1
  | Ok (Invoke.Value j) ->
      print j;
      Lwt.return_unit
  | Ok (Invoke.Pending receipt) ->
      print receipt;
      Lwt.return_unit
  | Ok (Invoke.Rejected body) ->
      prerr_endline
        (Yojson.Safe.to_string
           (Option.value body ~default:(`Assoc [ ("error", `String "Approval rejected") ])));
      Lwt.return_unit
  | Ok (Invoke.Failed message) ->
      prerr_endline message;
      Lwt.return_unit
  | Ok (Invoke.Items seq) ->
      seq (fun line ->
          print_string line;
          flush stdout;
          Lwt.return_unit)

let command argv =
  let token = Option.value (Sys.getenv_opt "UF_TOKEN") ~default:"" in
  let actor () =
    let+ verified = Auth.verify token in
    match verified with None -> raise (Remote.Rpc 401) | Some a -> a
  in
  let stdin () = In_channel.input_all In_channel.stdin in
  match argv with
  | [| _; "call"; name |] ->
      let* who = actor () in
      let* entries = Registry.visible token who in
      let args = Limits.parse (stdin ()) in
      let* result =
        Invoke.call who entries name args (Sys.getenv_opt "UF_KEY") (Sys.getenv_opt "UF_AT")
      in
      finish result
  | [| _; "preview"; name |] ->
      let entry = Registry.find (Registry.all "") name in
      if Option.is_none entry.pipeline then invalid_arg "Expected a pipeline";
      let* result = Operation.invoke entry (Limits.parse (stdin ())) in
      finish (Result.map (fun value -> Invoke.Value value) result)
  | [| _; "observe"; mode |] -> Jobs.observe (mode = "once")
  | [| _; "queue-stats" |] ->
      let+ value = Jobs.queue_stats () in
      print value
  | [| _; "topics" |] ->
      print (Yojson.Safe.Util.member "topics" (Subscriptions.manifest ()));
      Lwt.return_unit
  | [| _; "subscriptions" |] ->
      let+ value = Subscriptions.list () in
      print value
  | [| _; "subscriptions"; "retire"; name |] ->
      let+ value = Jobs.rpc "retire" [ ("name", `String name) ] in
      print value
  | [| _; "subscriptions"; "activate"; subject |] ->
      let+ value = Subscriptions.activate subject in
      print value
  | [| _; ("retry" | "skip") as action; id |] ->
      let+ value = Subscriptions.resolve id (action = "retry") in
      print value
  | [| _; "agent" |] ->
      let* who = actor () in
      let* result = Agent.run token who (stdin ()) in
      finish result
  | [| _; "status"; id |] ->
      let* who = actor () in
      let* entries = Registry.visible token who in
      let+ job = Jobs.status who entries id in
      print job
  | [| _; "worker"; mode |] ->
      let+ job = Jobs.worker (mode = "loop") in
      print job
  | [| _; ("approve" | "reject") as decision; id |] ->
      let+ receipt =
        Jobs.rpc "decide" [ ("ref", `String id); ("approve", `Bool (decision = "approve")) ]
      in
      print receipt
  | _ -> invalid_arg "Unknown local command"

let run argv =
  try Lwt_main.run (Lwt.finalize (fun () -> command argv) Trace.flush) with
  | Lwt_unix.Timeout ->
      prerr_endline "uf: execution deadline exceeded";
      exit 1
  | Limits.Invalid_json ->
      prerr_endline "uf: malformed JSON";
      exit 1
  | Remote.Rpc code -> (
      match Remote.unreachable_url () with
      | Some base ->
          Printf.eprintf
            "uf: request rejected (%d): cannot reach PostgREST at %s. Start the database services \
             with `docker compose up -d --wait` (or check `uf doctor --postgrest %s`).\n"
            code base base;
          exit 1
      | None ->
          Printf.eprintf "uf: request rejected (%d)\n" code;
          exit 1)
  | _ ->
      prerr_endline "uf: execution failed";
      exit 1
