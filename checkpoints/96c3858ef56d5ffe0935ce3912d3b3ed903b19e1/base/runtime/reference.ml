open Operation

let content ?sample ?(name = "") schema =
  let fields =
    match sample with
    | None -> []
    | Some value ->
        if Result.is_error (Mcp_kit.Schema.validate_input schema value) then
          failwith ("Invalid input example in requests.json for " ^ name)
        else [ ("example", value) ]
  in
  `Assoc [ ("application/json", `Assoc (("schema", schema) :: fields)) ]

let response description = `Assoc [ ("description", `String description) ]
let secured = `List [ `Assoc [ ("bearer", `List []) ] ]

let run_headers =
  `Assoc
    [
      ( "Location",
        `Assoc
          [
            ("description", `String "Resume this operation with GET.");
            ("schema", `Assoc [ ("type", `String "string"); ("format", `String "uri-reference") ]);
          ] );
      ("Retry-After", `Assoc [ ("description", `String "Seconds before retrying."); ("schema", Contract.field "integer") ]);
    ]

let parameter (_, name, ty) =
  `Assoc
    [
      ("in", `String "header");
      ("name", `String name);
      ("required", `Bool true);
      ("schema", Contract.field ty);
    ]

let status_path entries =
  let param =
    `Assoc
      [
        ("name", `String "id");
        ("in", `String "path");
        ("required", `Bool true);
        ("schema", `Assoc [ ("type", `String "string"); ("format", `String "uuid") ]);
      ]
  in
  let body = Contract.status_union entries in
  ( "/runs/{id}",
    `Assoc
      [
        ( "get",
          `Assoc
            [
              ("summary", `String "Read the state and result of your run");
              ("security", secured);
              ("parameters", `List [ param ]);
              ( "responses",
                `Assoc
                  [
                    ("200", `Assoc [ ("description", `String "Run"); ("content", content body) ]);
                    ("403", response "Forbidden");
                    ("404", response "Missing");
                  ] );
            ] );
      ] )

let resume_get t =
  let query =
    `Assoc
      [
        ("name", `String "run_id");
        ("in", `String "query");
        ("required", `Bool true);
        ("schema", `Assoc [ ("type", `String "string"); ("format", `String "uuid") ]);
      ]
  in
  `Assoc
    [
      ("summary", `String ("Resume " ^ t.description));
      ("security", secured);
      ("parameters", `List [ query ]);
      ( "responses",
        `Assoc
          [
            ("200", `Assoc [ ("description", `String "Completed result"); ("content", content t.output) ]);
            ("202", `Assoc [ ("description", `String "Still pending"); ("headers", run_headers) ]);
            ("409", `Assoc [ ("description", `String "Workflow declined by approval");
                ("content", content (Contract.object_schema [ ("error", Contract.field "string");
                    ("code", Contract.const "approval_declined") ])) ]);
            ( "422",
              `Assoc [ ("description", `String "Typed domain rejection"); ("content", content (Domain.schema t.errors)) ] );
            ("401", response "Unauthorized");
            ("403", response "Forbidden");
            ("404", response "Run missing or belongs to another operation");
            ("503", response "Run failed or dependency unavailable");
          ] );
    ]

let path t =
  let input = input_schema t t.input and output = t.output in
  let sample = List.assoc_opt t.name (Yojson.Safe.Util.to_assoc Page.samples) in
  let deferred = Policy.deferred t.policy in
  let media =
    if t.policy.execution = Stream then
      `Assoc [ ("application/x-ndjson", `Assoc [ ("schema", output) ]) ]
    else content (Contract.output t)
  in
  let ok =
    if deferred then `Assoc [ ("description", `String "Accepted"); ("headers", run_headers) ]
    else `Assoc [ ("description", `String "Success"); ("content", media) ]
  in
  let post =
    `Assoc
      (metadata "x-" t
      @ [
          ("tags", `List [ `String t.group ]);
          ("x-source", `String (label t.source));
          ("x-scope", `String (grants t));
          ("security", secured);
          ("x-execution", `String (Policy.mode t.policy));
          ("x-mcp", `Bool (Policy.mcp t.policy));
          ("x-protocols", Policy.protocol_json t.policy);
          ("x-approval", `Bool t.policy.approval);
          ("x-result-schema", t.output);
          ("x-error-schema", Domain.schema t.errors);
          ("parameters", `List (List.map parameter (Contract.params t)));
          ("operationId", `String t.name);
          ("summary", `String t.description);
          ("requestBody", `Assoc [ ("required", `Bool true); ("content", content ?sample ~name:t.name input) ]);
          ( "responses",
            `Assoc
              [
            ((if deferred then "202" else "200"), ok);
                ("409", response "Idempotency conflict");
                ("401", response "Unauthorized");
                ("403", response "Forbidden");
                ("404", response "Missing");
                ("413", response "Request too large");
                ("502", response "RPC error");
                ("503", response "Busy or deadline exceeded");
                ("504", response "Dependency timeout");
                ("400", response "Malformed JSON");
                ( "422",
                  if t.errors = [] then response "Invalid arguments"
                  else
                    `Assoc
                      [
                        ("description", `String "Invalid arguments or a declared business error");
                        ("content", content (Domain.schema t.errors));
                      ] );
                ("500", response "Contract failure");
              ] );
        ])
  in
  ("/" ^ t.name,
   `Assoc
     ([ ("post", post) ]
     @ if deferred then [ ("get", resume_get t) ] else []))

let openapi entries =
  let entries = Registry.for_protocol Http entries in
  let extra =
    if List.exists (fun t -> Policy.deferred t.policy) entries then [ status_path entries ] else []
  in
  `Assoc
    [
      ("openapi", `String "3.1.0");
      ("info", `Assoc [ ("title", `String "Universal Functions"); ("version", `String "0.5.0") ]);
      ( "components",
        `Assoc
          [
            ( "securitySchemes",
              `Assoc
                [
                  ( "bearer",
                    `Assoc
                      [
                        ("type", `String "http");
                        ("scheme", `String "bearer");
                        ("bearerFormat", `String "JWT");
                        ( "description",
                          `String
                            (match Page.oidc with
                            | None -> "Local access token issued by uf token"
                            | Some (issuer, audience, scope) ->
                                Printf.sprintf "RS256 access token from %s for %s with grants in %s"
                                  issuer audience scope) );
                      ] );
                ] );
          ] );
      ( "tags",
        `List
          (List.map (fun t -> t.group) entries
          |> List.sort_uniq String.compare
          |> List.map (fun name -> `Assoc [ ("name", `String name) ])) );
      ("paths", `Assoc (List.map path entries @ extra));
    ]
  |> Yojson.Safe.to_string
