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

let path t =
  let input = t.input and output = t.output in
  let sample = List.assoc_opt t.name (Yojson.Safe.Util.to_assoc Page.samples) in
  let ok = `Assoc [ ("description", `String "Success"); ("content", content output) ] in
  let post =
    `Assoc
      [
        ("tags", `List [ `String t.group ]);
        ("x-source", `String (label t.source));
        ("x-scope", `String t.scope);
        ("security", `List [ `Assoc [ ("bearer", `List []) ] ]);
        ("operationId", `String t.name);
        ("summary", `String t.description);
        ("requestBody", `Assoc [ ("required", `Bool true); ("content", content ?sample input) ]);
        ( "responses",
          `Assoc
            [
              ("200", ok);
              ("401", response "Unauthorized");
              ("403", response "Forbidden");
              ("404", response "Missing");
              ("502", response "RPC error");
              ("400", response "Malformed JSON");
              ("422", response "Invalid arguments");
              ("500", response "Contract failure");
            ] );
      ]
  in
  ("/" ^ t.name, `Assoc [ ("post", post) ])

let openapi entries =
  `Assoc
    [
      ("openapi", `String "3.1.0");
      ("info", `Assoc [ ("title", `String "Universal Functions"); ("version", `String "0.3.0") ]);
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
                      ] );
                ] );
          ] );
      ( "tags",
        `List
          (List.map (fun t -> t.group) entries
          |> List.sort_uniq String.compare
          |> List.map (fun name -> `Assoc [ ("name", `String name) ])) );
      ("paths", `Assoc (List.map path entries));
    ]
  |> Yojson.Safe.to_string
