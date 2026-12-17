type json = Yojson.Safe.t
type source = Native | Postgres

let label = function Native -> "OCaml" | Postgres -> "PostgreSQL"

type t = {
  policy : Policy.t;
  stream : (json -> (json Seq.t, string) result Lwt.t) option;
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

let make ?(policy = Policy.default) ?(source = Native) ?(group = "General") ~name ~description
    ~scope ~input ~output decode encode handler =
  let run args =
    match decode args with
    | Error _ -> Lwt.return (Error "Invalid arguments")
    | Ok q -> Lwt.map (Result.map encode) (handler q)
  in
  { policy; stream = None; source; group; name; description; scope; input; output; run }

let make_stream ~policy ~group ~name ~description ~scope ~input ~output decode encode handler =
  let stream args =
    match decode args with
    | Error _ -> Lwt.return (Error "Invalid arguments")
    | Ok q -> Lwt.map (Result.map (Seq.map encode)) (handler q)
  in
  let run _ = Lwt.return (Error "Stream only") in
  {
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
