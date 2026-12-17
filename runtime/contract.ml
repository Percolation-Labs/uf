open Operation

let object_schema fields =
  `Assoc
    [
      ("type", `String "object");
      ("properties", `Assoc fields);
      ("required", `List (List.map (fun (name, _) -> `String name) fields));
      ("additionalProperties", `Bool false);
    ]

let field ty = `Assoc [ ("type", `String ty) ]
let receipt = object_schema [ ("run_id", field "string"); ("state", field "string") ]
let output t = if Policy.deferred t.policy then receipt else t.output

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
