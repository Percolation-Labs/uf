type json = Yojson.Safe.t
type source = Native | Postgres

let label = function Native -> "OCaml" | Postgres -> "PostgreSQL"

type t = {
  policy : Policy.t;
  errors : json list;
  stream : (json -> (json Seq.t, Domain.failure) result Lwt.t) option;
  source : source;
  group : string;
  name : string;
  description : string;
  scope : string;
  input : json;
  output : json;
  run : json -> (json, Domain.failure) result Lwt.t;
}

let sync f x = Lwt.return (f x)
let map_error f handler q = Lwt.map (Result.map_error f) (handler q)

let make ?(errors = []) ?(policy = Policy.default) ?(source = Native) ?(group = "General") ~name
    ~description ~scope ~input ~output decode encode handler =
  let run args =
    match decode args with
    | Error _ -> Lwt.return (Error (Domain.Invalid "Invalid arguments"))
    | Ok q -> Lwt.map (Result.map encode) (handler q)
  in
  { errors; policy; stream = None; source; group; name; description; scope; input; output; run }

let make_stream ~errors ~policy ~group ~name ~description ~scope ~input ~output decode encode
    handler =
  let stream args =
    match decode args with
    | Error _ -> Lwt.return (Error (Domain.Invalid "Invalid arguments"))
    | Ok q -> Lwt.map (Result.map (Seq.map encode)) (handler q)
  in
  let run _ = Lwt.return (Error (Domain.Invalid "Stream only")) in
  {
    errors;
    policy;
    stream = Some stream;
    source = Native;
    group;
    name;
    description;
    scope;
    input;
    output;
    run;
  }

let describe t =
  `Assoc
    [
      ("name", `String t.name);
      ("operation_id", `String t.name);
      ("group", `String t.group);
      ("source", `String (label t.source));
      ("description", `String t.description);
      ("scope", `String t.scope);
      ("execution", `String (Policy.mode t.policy));
      ("mcp", `Bool (Policy.mcp t.policy));
      ("agent", `Bool t.policy.agent);
      ("approval", `Bool t.policy.approval);
      ("retry", `Int t.policy.retries);
      ("input", t.input);
      ("output", t.output);
      ("errors", `List t.errors);
    ]

let invoke t args =
  let open Lwt.Syntax in
  if Result.is_error (Mcp_kit.Schema.validate_input t.input args) then
    Lwt.return (Error (Domain.Invalid "Invalid arguments"))
  else
    let+ result = t.run args in
    match result with
    | Ok value when Result.is_error (Mcp_kit.Schema.validate t.output value) ->
        raise (Remote.Rpc 502)
    | Error (Domain.Rejected _ as err)
      when Result.is_error (Mcp_kit.Schema.validate (Domain.schema t.errors) (Domain.body err)) ->
        raise (Remote.Rpc 502)
    | _ -> result
