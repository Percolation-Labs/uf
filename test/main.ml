let () =
  Printexc.record_backtrace true;
  match Array.to_list Sys.argv with
  | [ _; "contracts" ] ->
      Contracts.main ();
      print_endline "PASS contracts"
  | [ _; "keycloak" ] ->
      Keycloak.main ();
      print_endline "PASS keycloak"
  | [ _; "grpc" ] ->
      Limits.grpc ();
      print_endline "PASS grpc"
  | [ _; "oidc" ] ->
      Oidc.main ();
      print_endline "PASS oidc"
  | [ _; "telemetry" ] ->
      Telemetry.main ();
      print_endline "PASS telemetry"
  | [ _; "events" ] ->
      Events.main ();
      print_endline "PASS events"
  | [ _; "recollect" ] ->
      Recollect.main ();
      print_endline "PASS recollect"
  | [ _; "recollect_local" ] ->
      Recollect_local.main ();
      print_endline "PASS recollect_local"
  | [ _; "recollect_graph" ] ->
      Recollect_graph.main ();
      print_endline "PASS recollect_graph"
  | [ _; "webhooks" ] ->
      Webhooks.main ();
      print_endline "PASS webhooks"
  | [ _; "local_libs" ] ->
      Local_libs.main ();
      print_endline "PASS local_libs"
  | [ _; "policies" ] ->
      Policies.main ();
      print_endline "PASS policies"
  | [ _; "visibility" ] ->
      Visibility.main ();
      print_endline "PASS visibility"
  | [ _; "limits" ] ->
      Limits.main ();
      print_endline "PASS limits"
  | [ _; "queues" ] ->
      Queues.main ();
      print_endline "PASS queues"
  | [ _; "pipelines" ] ->
      Pipelines.main ();
      print_endline "PASS pipelines"
  | [ _; "workflows" ] ->
      Workflows.main ();
      print_endline "PASS workflows"
  | [ _; "execution" ] ->
      Execution.main ();
      print_endline "PASS execution"
  | _ -> failwith "Choose a test suite"
