open Support
open Yojson.Safe.Util

let rpc_result base name args = field (field (tool base name args) "result") "structuredContent"
let id j = string j "run_id"
let submit name key = local name [ "--key"; key ] |> id

let parity base n =
  eq (result (post base "quote" order)) (json {|{"amount":12}|});
  eq (rpc_result base "quote" order) (local "quote" []);
  assert (code (post base "normalize" order) = 403);
  let c, h, rows = run (request ~headers:(bearer ()) ~body:(text order) (base ^ "/installments")) in
  assert (c = 200);
  has (Option.get (Cohttp.Header.get h "content-type")) "ndjson";
  let values = String.split_on_char '\n' (String.trim rows) |> List.map json in
  assert (
    List.length values = 3
    && List.fold_left (fun n j -> n + to_int (field j "amount")) 0 values = 12);
  assert (code (post base "estimate" order) = 400);
  let ref = submit "estimate" "one" in
  let pending =
    rpc_result base "estimate" (json {|{"units":3,"price":4,"idempotency_key":"one"}|})
  in
  eq pending
    (`Assoc
       [
         ("kind", `String "pending");
         ("operation", `String "estimate");
         ("run_id", `String ref);
         ("state", `String "queued");
       ]);
  let headers = ("Idempotency-Key", "one") :: bearer () in
  let c, h, _ = http ~headers ~body:order (base ^ "/estimate") in
  assert (c = 202);
  has (Option.get (Cohttp.Header.get h "location")) ref;
  assert (code (http ~headers ~body:(json {|{"units":3,"price":2}|}) (base ^ "/estimate")) = 409);
  let results =
    run (Lwt.all (List.init 2 (fun _ -> command [ uf; "worker"; "--once" ]))) |> List.map json
  in
  assert (List.length (List.filter (( = ) (`Assoc [])) results) = 1);
  eq (field (status ref) "result") (json {|{"amount":12}|});
  assert (
    string (rpc_result base "estimate" (`Assoc [ ("run_id", `String ref) ])) "kind" = "completed");
  assert (
    code (http ~meth:`GET ~headers:(auth (token ~subject:"other" ())) (base ^ "/runs/" ^ ref)) = 404);
  let denied =
    local ~body:(json {|{"units":0,"price":4}|}) "estimate" [ "--key"; "domain" ] |> id
  in
  assert (string (work ()) "state" = "rejected");
  assert (code (get base ("/estimate?run_id=" ^ denied)) = 422);
  assert (
    string (rpc_result base "estimate" (`Assoc [ ("run_id", `String denied) ])) "kind" = "rejected");
  let headers = bearer () in
  has (Wire.call ~headers (n + 1) "Quote" "submit {input {units:3 price:4}}") "amount: 12";
  Wire.denied (n + 1) "Quote" Grpc.Status.Unauthenticated;
  Wire.denied
    ~headers:(auth (token ~subject:"other" ()))
    (n + 1) "Estimate" Grpc.Status.Permission_denied;
  List.iter
    (fun (units, outcome) ->
      let reply =
        Wire.call ~headers (n + 1) "Estimate"
          (Printf.sprintf "submit {input {units:%d price:4} idempotency_key:\"grpc-%d\"}" units
             units)
      in
      let ref = Wire.value reply "run_id" in
      ignore (work ());
      has (Wire.call ~headers (n + 1) "Estimate" (Printf.sprintf "resume {run_id:%S}" ref)) outcome)
    [ (3, "completed"); (0, "invalid_order") ]

let replay base =
  let submit () =
    request
      ~headers:(("Idempotency-Key", "race") :: bearer ())
      ~body:(text order) (base ^ "/estimate")
  in
  let responses = run (Lwt.all (List.init 16 (fun _ -> submit ()))) in
  let ids =
    List.map
      (fun (c, h, _) ->
        assert (c = 202);
        Option.get (Cohttp.Header.get h "location"))
      responses
  in
  assert (List.length (List.sort_uniq String.compare ids) = 1);
  assert (sql "select count(*) from uf.runs where request_key='race'" = "1");
  ignore (work ());
  eq (work ()) (`Assoc [])

let transitions base =
  let ref = submit "review" "approved" in
  eq (work ()) (`Assoc []);
  assert (string (status ref) "state" = "waiting");
  ignore (cli [ "approve"; ref ]);
  assert (string (work ()) "state" = "queued");
  assert (field (status ref) "step" = `Int 1);
  assert (string (work ()) "state" = "succeeded");
  let ref = submit "review" "denied" in
  ignore (cli [ "reject"; ref ]);
  let c, _, j = get base ("/review?run_id=" ^ ref) in
  assert (c = 409 && string j "code" = "approval_declined");
  assert (field (status ref) "domain_error" = `Null);
  let ref = submit "review" "revoked" in
  ignore (cli [ "approve"; ref ]);
  ignore (work ());
  ignore (sql "delete from uf.grants where fn='normalize'");
  assert (string (work ()) "state" = "failed");
  assert (code (get base ("/runs/" ^ ref)) = 403);
  grant "normalize" "quote:read";
  assert (string (status ref) "error" = "revoked");
  let c, _, j = get base ("/review?run_id=" ^ ref) in
  assert (c = 503 && string j "code" = "run_failed")

let recovery () =
  let ref = submit "estimate" "crash" in
  let job = claim ref in
  eq (work ()) (`Assoc []);
  ignore (sql ("update uf.runs set lease_until=now() where id=" ^ q ref));
  assert (string (work ()) "state" = "succeeded");
  ignore
    (sql ~deny:true
       ("select api.uf_finish(" ^ q ref ^ "," ^ q (string job "lease") ^ ",'done','{}')"));
  let ref = submit "estimate" "retry" in
  for _ = 1 to 3 do
    ignore (sql ("update uf.runs set due=now() where id=" ^ q ref));
    ignore (claim ref);
    ignore (sql ("select api.uf_finish(id,lease,'exception',null) from uf.runs where id=" ^ q ref))
  done;
  assert (string (status ref) "error" = "exception");
  assert (sql ("select attempts from uf.runs where id=" ^ q ref) = "3")

let upgrades () =
  let original = read "functions.ml" in
  ignore (cmd [ "cp"; ".uf/server"; "old-server" ]);
  let ref = submit "estimate" "before-upgrade" in
  write "functions.ml" (original ^ "\n(* new deployment *)\n");
  build ();
  eq (work ()) (`Assoc []);
  has (cli ~body:order ~deny:true [ "call"; "estimate"; "--key"; "before-upgrade" ]) "409";
  let secret =
    read ".env" |> String.trim |> String.split_on_char '=' |> List.tl |> String.concat "="
  in
  env "UF_SECRET" secret;
  ignore (cmd [ "./old-server"; "worker"; "once" ]);
  eq (field (status ref) "result") (json {|{"amount":12}|});
  with_server (fun base _ _ -> assert (code (get base ("/estimate?run_id=" ^ ref)) = 200));
  write "functions.ml" (replace original "amount" "subtotal");
  build ();
  with_server (fun base _ _ ->
      assert (code (get base ("/estimate?run_id=" ^ ref)) = 502);
      eq (field (result (get base ("/runs/" ^ ref))) "result") (json {|{"amount":12}|}))

let model () =
  let target = ref "quote" in
  mock
    (fun req raw ->
      assert (Cohttp.Header.get (Cohttp.Request.headers req) "authorization" = None);
      let tools = list (json raw) "tools" in
      assert (List.map (fun t -> string (field t "function") "name") tools = [ "quote" ]);
      let call =
        `Assoc
          [
            ("function", `Assoc [ ("name", `String !target); ("arguments", `String (text order)) ]);
          ]
      in
      let message = `Assoc [ ("message", `Assoc [ ("tool_calls", `List [ call ]) ]) ] in
      reply (`Assoc [ ("choices", `List [ message ]) ]))
    (fun base ->
      env "UF_MODEL_URL" (base ^ "/v1/chat/completions");
      eq (json (cli ~body:(`String "quote") [ "agent" ])) (json {|{"amount":12}|});
      target := "normalize";
      has (cli ~body:(`String "quote") ~deny:true [ "agent" ]) "403")

let main () =
  with_project ~db:true "platform" (fun () ->
      build ();
      login ();
      Contracts.consumer ();
      let checks = load "checks.json" |> to_list in
      ignore (cli [ "check" ]);
      save "checks.json"
        (`List
           (List.mapi
              (fun i j ->
                if i = 0 then
                  `Assoc (("expected", `Assoc []) :: List.remove_assoc "expected" (to_assoc j))
                else j)
              checks));
      has (cli ~deny:true [ "check" ]) "differs from expected";
      with_server (fun base n _ ->
          parity base n;
          replay base;
          transitions base;
          recovery ());
      model ();
      upgrades ())
