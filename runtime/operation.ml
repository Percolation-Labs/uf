type json = Yojson.Safe.t
type source = Native | Postgres

let label = function Native -> "OCaml" | Postgres -> "PostgreSQL"

type t = {
  source : source;
  group : string;
  name : string;
  description : string;
  scope : string;
  input : json;
  output : json;
  run : json -> (json, string) result Lwt.t;
}

let sync f x = Lwt.return (f x)

let make ?(source = Native) ?(group = "General") ~name ~description ~scope ~input ~output decode
    encode handler =
  let run args =
    match decode args with
    | Error _ -> Lwt.return (Error "Invalid arguments")
    | Ok q -> Lwt.map (Result.map encode) (handler q)
  in
  { source; group; name; description; scope; input; output; run }

let describe t =
  `Assoc
    [
      ("name", `String t.name);
      ("operation_id", `String t.name);
      ("group", `String t.group);
      ("source", `String (label t.source));
      ("description", `String t.description);
      ("scope", `String t.scope);
      ("input", t.input);
      ("output", t.output);
    ]

let invoke t args =
  let open Lwt.Syntax in
  if Result.is_error (Mcp_kit.Schema.validate_input t.input args) then
    Lwt.return (Error "Invalid arguments")
  else
    let+ result = t.run args in
    match result with
    | Ok value when Result.is_error (Mcp_kit.Schema.validate t.output value) ->
        raise (Remote.Rpc 502)
    | _ -> result
