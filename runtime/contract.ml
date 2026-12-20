open Operation

let object_schema ?(optional = []) fields =
  `Assoc
    [
      ("type", `String "object");
      ("properties", `Assoc fields);
      ( "required",
        `List
          (List.filter_map
             (fun (name, _) -> if List.mem name optional then None else Some (`String name))
             fields) );
      ("additionalProperties", `Bool false);
    ]

let field ty = `Assoc [ ("type", `String ty) ]
let string value = `String value
let const value = `Assoc [ ("const", string value) ]
let nullable schema = `Assoc [ ("anyOf", `List [ schema; field "null" ]) ]

let operation_field t = ("operation", const t.name)

let receipt t =
  object_schema
    [
      ("kind", const "accepted");
      operation_field t;
      ("run_id", `Assoc [ ("type", string "string"); ("format", string "uuid") ]);
      ("state", `Assoc [ ("enum", `List [ string "queued"; string "waiting" ]) ]);
    ]

let output t = t.output

let error_schema t = Domain.schema t.errors

let rec without_nested_dialect = function
  | `Assoc fields ->
      `Assoc
        (List.filter_map
           (fun (name, value) ->
             if name = "$schema" then None else Some (name, without_nested_dialect value))
           fields)
  | `List values -> `List (List.map without_nested_dialect values)
  | value -> value

let kind name = ("kind", const name)

let pending t =
  object_schema
    [
      kind "pending";
      operation_field t;
      ("run_id", `Assoc [ ("type", string "string"); ("format", string "uuid") ]);
      ( "state",
        `Assoc [ ("enum", `List (List.map string [ "queued"; "waiting"; "running" ]) ) ] );
    ]

let completed t =
  object_schema
    [ kind "completed"; operation_field t; ("result", without_nested_dialect t.output) ]

let rejected t =
  object_schema
    [ kind "rejected"; operation_field t; ("domain_error", without_nested_dialect (error_schema t)) ]

let declined t =
  object_schema [ kind "declined"; operation_field t; ("reason", const "approval") ]

let invocation_output t =
  if not (Policy.deferred t.policy) then t.output
  else
    `Assoc
      [
        ( "oneOf",
          `List
            [ pending t; completed t; rejected t; declined t ] );
      ]

let status_fields t state extra =
  let common =
    [
      operation_field t;
      ("run_id", field "string");
      ("state", const state);
      ("step", field "integer");
      ("tasks", `Assoc [ ("type", string "array"); ("items", field "object") ]);
      ("history", `Assoc [ ("type", string "array"); ("items", field "object") ]);
      ("diagram", field "string");
      ("result", `Assoc []);
      ("domain_error", `Assoc []);
      ("error", `Assoc []);
    ]
  in
  let optional =
    [ "step"; "tasks"; "history"; "diagram"; "domain_error" ]
    @ (if state = "succeeded" then [] else [ "result" ])
    @ (if state = "failed" then [] else [ "error" ])
  in
  object_schema
    ~optional
    (List.filter (fun (name, _) -> not (List.mem_assoc name extra)) common @ extra)

let status t =
  let rows =
    [
      status_fields t "queued" [];
      status_fields t "waiting" [];
      status_fields t "running" [];
      status_fields t "succeeded" [ ("result", without_nested_dialect t.output) ];
      status_fields t "failed" [ ("error", field "string") ];
      status_fields t "rejected"
        [ ("domain_error", nullable (without_nested_dialect (error_schema t))) ];
    ]
  in
  `Assoc [ ("oneOf", `List rows) ]

let status_union entries =
  let rows =
    List.filter (fun t -> Policy.deferred t.policy) entries
    |> List.concat_map (fun t -> Yojson.Safe.Util.(member "oneOf" (status t) |> to_list))
  in
  without_nested_dialect (`Assoc
    [ ("oneOf", `List rows) ])

let params t =
  if not (Policy.deferred t.policy) then []
  else
    ("idempotency_key", "Idempotency-Key", "string")
    :: (if t.policy.execution = Scheduled then [ ("run_at", "X-UF-Run-At", "integer") ] else [])

let input t =
  let open Yojson.Safe.Util in
  match params t with
  | [] -> t.input
  | controls ->
      let fields = member "properties" t.input |> to_assoc in
      let extra =
        List.map
          (fun (name, _, ty) ->
            if List.mem_assoc name fields then invalid_arg ("Reserved field " ^ name);
            (name, field ty))
          controls
      in
      let required = member "required" t.input |> to_list in
      `Assoc
        (("required", `List (required @ List.map (fun (k, _) -> `String k) extra))
        :: List.remove_assoc "required" (to_assoc (object_schema (fields @ extra))))

let invocation_input t =
  if not (Policy.deferred t.policy) then input t
  else
    `Assoc
      [
        ("oneOf", `List [ without_nested_dialect (input t); object_schema [ ("run_id", field "string") ] ]);
      ]

let resume_id args = Yojson.Safe.Util.member "run_id" args

let split t args =
  let open Yojson.Safe.Util in
  let keys = params t in
  let control field =
    if List.exists (fun (k, _, _) -> k = field) keys then
      match member field args with
      | `String s -> Some s
      | `Int n -> Some (string_of_int n)
      | _ -> None
    else None
  in
  let body =
    to_assoc args |> List.filter (fun (k, _) -> not (List.exists (fun (x, _, _) -> x = k) keys))
  in
  (`Assoc body, control "idempotency_key", control "run_at")
