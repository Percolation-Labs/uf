open Operation

let content schema = `Assoc [ ("application/json", `Assoc [ ("schema", schema) ]) ]
let response description = `Assoc [ ("description", `String description) ]

let path t =
  let input = t.input and output = t.output in
  let ok = `Assoc [ ("description", `String "Success"); ("content", content output) ] in
  let post =
    `Assoc
      [
        ("tags", `List [ `String (label t.source) ]);
        ("x-scope", `String t.scope);
        ("security", `List [ `Assoc [ ("bearer", `List []) ] ]);
        ("operationId", `String t.name);
        ("summary", `String t.description);
        ("requestBody", `Assoc [ ("required", `Bool true); ("content", content input) ]);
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
      ("info", `Assoc [ ("title", `String "Universal Functions"); ("version", `String "0.2.1") ]);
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
      ("paths", `Assoc (List.map path entries));
    ]
  |> Yojson.Safe.to_string
