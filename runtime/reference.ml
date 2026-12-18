open Operation

let content ?sample schema =
  let fields =
    match sample with
    | None -> []
    | Some value ->
        if Result.is_error (Mcp_kit.Schema.validate_input schema value) then
          failwith "Invalid input example in requests.json"
        else [ ("example", value) ]
  in
  `Assoc [ ("application/json", `Assoc (("schema", schema) :: fields)) ]

let response description = `Assoc [ ("description", `String description) ]
let secured = `List [ `Assoc [ ("bearer", `List []) ] ]

let parameter (_, name, ty) =
  `Assoc
    [
      ("in", `String "header");
      ("name", `String name);
      ("required", `Bool true);
      ("schema", Contract.field ty);
    ]

let status_path =
  let param =
    `Assoc
      [
        ("name", `String "id");
        ("in", `String "path");
        ("required", `Bool true);
        ("schema", `Assoc [ ("type", `String "string"); ("format", `String "uuid") ]);
      ]
  in
  let body =
    Contract.object_schema
      [
        ("operation", Contract.field "string");
        ("state", Contract.field "string");
        ("run_id", Contract.field "string");
        ("step", Contract.field "integer");
        ("result", `Assoc []);
        ("error", `Assoc []);
      ]
  in
  let body =
    let fields = Yojson.Safe.Util.to_assoc body in
    let properties = Yojson.Safe.Util.(member "properties" body |> to_assoc) in
    let rows = `Assoc [ ("type", `String "array"); ("items", Contract.field "object") ] in
    `Assoc
      (( "properties",
         `Assoc
           (properties
           @ [ ("tasks", rows); ("history", rows); ("diagram", Contract.field "string") ]) )
      :: List.remove_assoc "properties" fields)
  in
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
    `Assoc
      [ ("description", `String (if deferred then "Accepted" else "Success")); ("content", media) ]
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
          ("x-approval", `Bool t.policy.approval);
          ("x-result-schema", output);
          ("parameters", `List (List.map parameter (Contract.params t)));
          ("operationId", `String t.name);
          ("summary", `String t.description);
          ("requestBody", `Assoc [ ("required", `Bool true); ("content", content ?sample input) ]);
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
  ("/" ^ t.name, `Assoc [ ("post", post) ])

let openapi entries =
  let extra =
    if List.exists (fun t -> Policy.deferred t.policy) entries then [ status_path ] else []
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
