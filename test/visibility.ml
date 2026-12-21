open Support
open Yojson.Safe.Util

let names rows = List.map (fun j -> string j "name") rows |> List.sort String.compare
let denied j = field j "error" <> `Null || field (field j "result") "isError" = `Bool true

let listing port headers =
  Wire.call ~headers ~service:"uf.discovery.v1.Discovery" ~file:"discovery"
    ~package:"uf.discovery.v1" port "List" ""

let main () =
  with_project ~db:true "platform" (fun () ->
      List.iter
        (fun p -> write p (read (root ^ "/examples/profiles/" ^ p)))
        [ "functions.ml"; "policies.ml" ];
      let extra =
        List.map
          (fun (name, protocol) ->
            Printf.sprintf
              "\n\
               let%%universal %s : order -> (total,string) result = calculate\n\
               [@@description \"Visibility\"] [@@execution Durable] [@@policy Policy.protocols [%s]]\n"
              name protocol)
          [ ("rest_job", "Http"); ("mcp_job", "Mcp"); ("grpc_job", "Grpc"); ("local_job", "") ]
      in
      write "functions.ml" (read "functions.ml" ^ String.concat "" extra);
      build ();
      let catalog = load ".uf/functions.json" |> to_list in
      ignore (sql "delete from uf.grants");
      List.iter (fun j -> grant (string j "name") (string j "scope")) catalog;
      env "UF_TOKEN" (token ~scopes:"read audit:read" ());
      let expected protocol =
        List.filter (fun j -> List.mem (`String protocol) (list j "protocols")) catalog |> names
      in
      let full = Sys.getenv "UF_TOKEN" in
      List.iter
        (fun anonymous ->
          let cfg = load "uf.json" |> to_assoc in
          save "uf.json"
            (`Assoc
               (("anonymous_discovery", `List (List.map (fun p -> `String p) anonymous))
               :: List.remove_assoc "anonymous_discovery" cfg));
          if anonymous <> [] then
            has (cli ~body:order ~deny:true [ "call"; "quote" ]) "Anonymous discovery changed";
          build ();
          with_server (fun base n _ ->
              List.iter
                (fun (jwt, excluded) ->
                  let headers = auth jwt in
                  let paths =
                    field (result (http ~meth:`GET ~headers (base ^ "/openapi.json"))) "paths"
                    |> to_assoc |> List.map fst
                    |> List.filter (( <> ) "/runs/{id}")
                    |> List.map (fun s -> String.sub s 1 (String.length s - 1))
                    |> List.sort String.compare
                  in
                  assert (paths = List.filter (fun n -> not (List.mem n excluded)) (expected "http"));
                  let tools =
                    list
                      (field (result (mcp ~headers base "tools/list" (`Assoc []))) "result")
                      "tools"
                    |> names
                  in
                  assert (tools = List.filter (fun n -> not (List.mem n excluded)) (expected "mcp"));
                  let wire = listing (n + 1) headers in
                  List.iter
                    (fun name ->
                      assert (
                        contains wire ("name: \"" ^ name ^ "\"") = not (List.mem name excluded)))
                    (expected "grpc"))
                [
                  (full, []);
                  (token ~scopes:"read" (), [ "audit" ]);
                  (token ~subject:"visitor" ~scopes:"read audit:read" (), names catalog);
                ];
              List.iter
                (fun protocol ->
                  let enabled = List.mem protocol anonymous in
                  match protocol with
                  | "http" ->
                      let response = http ~meth:`GET (base ^ "/openapi.json") in
                      assert (code response = if enabled then 200 else 401);
                      if enabled then
                        assert (
                          List.length (to_assoc (field (result response) "paths"))
                          >= List.length (expected protocol))
                  | "mcp" ->
                      let response = mcp ~headers:[] base "tools/list" (`Assoc []) in
                      assert (code response = if enabled then 200 else 401);
                      if enabled then
                        assert (
                          names (list (field (result response) "result") "tools")
                          = expected protocol)
                  | _ ->
                      if enabled then
                        List.iter
                          (fun name -> has (listing (n + 1) []) ("name: \"" ^ name ^ "\""))
                          (expected protocol)
                      else
                        Wire.denied ~service:"uf.discovery.v1.Discovery" (n + 1) "List"
                          Grpc.Status.Unauthenticated)
                [ "http"; "mcp"; "grpc" ];
              assert (
                code (http ~meth:`GET ~headers:(auth "invalid") (base ^ "/openapi.json")) = 401);
              assert (code (mcp ~headers:(auth "invalid") base "tools/list" (`Assoc [])) = 401);
              Wire.denied ~headers:(auth "invalid") ~service:"uf.discovery.v1.Discovery" (n + 1)
                "List" Grpc.Status.Unauthenticated;
              List.iter
                (fun j ->
                  let name = string j "name"
                  and durable = field j "execution" = `String "durable" in
                  let key = "visibility-" ^ name in
                  let headers = ("Idempotency-Key", key) :: auth full in
                  assert (
                    code (http ~headers ~body:order (base ^ "/" ^ name))
                    = if List.mem name (expected "http") then if durable then 202 else 200 else 403);
                  let args =
                    if durable then `Assoc (("idempotency_key", `String key) :: to_assoc order)
                    else order
                  in
                  assert ((not (denied (tool base name args))) = List.mem name (expected "mcp"));
                  if List.mem name (expected "grpc") then
                    has
                      (Wire.call ~headers:(auth full) (n + 1) (String.capitalize_ascii name)
                         (Printf.sprintf "submit {input {units:3 price:4} idempotency_key:%S}" key))
                      (if durable then "pending" else "completed")
                  else
                    Wire.denied ~headers:(auth full) (n + 1) (String.capitalize_ascii name)
                      Grpc.Status.Unimplemented;
                  if durable then (
                    let ref = local name [ "--key"; key ] |> Execution.id in
                    assert (
                      code (get base ("/runs/" ^ ref))
                      = if List.mem name (expected "http") then 200 else 403);
                    List.iter
                      (fun jwt ->
                        assert (
                          List.mem
                            (code
                               (http ~meth:`GET ~headers:(auth jwt)
                                  (base ^ "/" ^ name ^ "?run_id=" ^ ref)))
                            [ 401; 403; 404 ]);
                        let response =
                          mcp ~headers:(auth jwt) base "tools/call"
                            (`Assoc
                               [
                                 ("name", `String name);
                                 ("arguments", `Assoc [ ("run_id", `String ref) ]);
                               ])
                        in
                        assert (code response = 401 || denied (result response)))
                      [ ""; token ~subject:"visitor" () ]))
                catalog;
              ignore (sql "delete from uf.grants where fn='quote'");
              assert (code (post base "quote" order) = 403 && denied (tool base "quote" order));
              Wire.denied ~headers:(auth full) (n + 1) "Quote" Grpc.Status.Permission_denied;
              if List.mem "mcp" anonymous then
                assert (
                  List.mem "quote"
                    (names
                       (list
                          (field (result (mcp ~headers:[] base "tools/list" (`Assoc []))) "result")
                          "tools")));
              grant "quote" "read"))
        [ []; [ "http" ]; [ "mcp" ]; [ "grpc" ]; [ "http"; "mcp"; "grpc" ] ];
      let cfg = load "uf.json" |> to_assoc |> List.remove_assoc "anonymous_discovery" in
      List.iter
        (fun bad ->
          save "uf.json" (`Assoc (("anonymous_discovery", bad) :: cfg));
          has (cli ~deny:true [ "build" ]) "anonymous_discovery expects")
        [ `Bool true; `List [ `String "unknown" ]; `List [ `Int 1 ] ])
