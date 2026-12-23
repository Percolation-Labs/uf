type json = Yojson.Safe.t
type source = Native | Postgres
type stream_source = Sync_seq of json Seq.t | Async_stream of json Lwt_stream.t

let label = function Native -> "OCaml" | Postgres -> "PostgreSQL"

type t = {
  policy : Policy.t;
  topic : Topic.descriptor option;
  subscription : (string * Topic.descriptor) option;
  emits : Topic.descriptor option;
  pipeline : string list option;
  plan : (json -> (string * json) list -> Workflow.plan) option;
  errors : json list;
  stream : (json -> (stream_source, Domain.failure) result Lwt.t) option;
  source : source;
  group : string;
  name : string;
  description : string;
  scope : string;
  scopes : string list;
  input : json;
  output : json;
  run : json -> (json, Domain.failure) result Lwt.t;
}

let sync = Limits.blocking
let map_error f handler q = Lwt.map (Result.map_error f) (handler q)

let make ?(errors = []) ?(policy = Policy.default) ?(source = Native) ?(group = "General") ~name
    ~description ~scope ~input ~output decode encode handler =
  let scope = Security.scope policy.context.security scope in
  let run args =
    match decode args with
    | Error _ -> Lwt.return (Error (Domain.Invalid "Invalid arguments"))
    | Ok q -> Lwt.map (Result.map encode) (handler q)
  in
  {
    errors;
    plan = None;
    topic = None;
    subscription = None;
    emits = None;
    pipeline = None;
    policy;
    stream = None;
    source;
    group;
    name;
    description;
    scope;
    scopes = String.split_on_char ' ' scope;
    input;
    output;
    run;
  }

let make_stream ~errors ~policy ~group ~name ~description ~scope ~input ~output decode encode
    handler =
  let scope = Security.scope policy.Policy.context.security scope in
  let stream args =
    match decode args with
    | Error _ -> Lwt.return (Error (Domain.Invalid "Invalid arguments"))
    | Ok q -> Lwt.map (Result.map (fun s -> Sync_seq (Seq.map encode s))) (handler q)
  in
  let run _ = Lwt.return (Error (Domain.Invalid "Stream only")) in
  {
    errors;
    plan = None;
    topic = None;
    subscription = None;
    emits = None;
    pipeline = None;
    policy;
    stream = Some stream;
    source = Native;
    group;
    name;
    description;
    scope;
    scopes = String.split_on_char ' ' scope;
    input;
    output;
    run;
  }

let make_lwt_stream ~errors ~policy ~group ~name ~description ~scope ~input ~output decode encode
    handler =
  let scope = Security.scope policy.Policy.context.security scope in
  let stream args =
    match decode args with
    | Error _ -> Lwt.return (Error (Domain.Invalid "Invalid arguments"))
    | Ok q -> Lwt.map (Result.map (fun s -> Async_stream (Lwt_stream.map encode s))) (handler q)
  in
  let run _ = Lwt.return (Error (Domain.Invalid "Stream only")) in
  {
    errors;
    plan = None;
    topic = None;
    subscription = None;
    emits = None;
    pipeline = None;
    policy;
    stream = Some stream;
    source = Native;
    group;
    name;
    description;
    scope;
    scopes = String.split_on_char ' ' scope;
    input;
    output;
    run;
  }

let make_workflow ~errors ~policy ~group ~name ~description ~scope ~input ~output decode encode flow
    =
  let base =
    make ~errors ~policy ~group ~name ~description ~scope ~input ~output decode encode (fun _ ->
        invalid_arg "Workflow requires a worker")
  in
  let plan args previous =
    let q = Result.get_ok (decode args) in
    Workflow.plan encode previous (flow q)
  in
  { base with plan = Some plan }

let publisher ~name ~policy topic =
  let d = Topic.descriptor topic in
  let entry =
    make ~name ~policy ~group:"Topics" ~description:("Submit to topic " ^ d.name)
      ~scope:("topic:" ^ d.name ^ ":publish")
      ~input:d.schema ~output:Topic.receipt_jsonschema (Topic.decode topic) Topic.receipt_to_yojson
      (fun _ -> invalid_arg "Topic publication requires authenticated submission")
  in
  { entry with topic = Some d }

let subscribe ~name topic entry = { entry with subscription = Some (name, Topic.descriptor topic) }
let emit topic entry = { entry with emits = Some (Topic.descriptor topic) }
let grants t = String.concat " " t.scopes

let metadata prefix t =
  let c = t.policy.context in
  let grants =
    if c.security.grants <> [] || List.length t.scopes > 1 then
      [ (prefix ^ "scopes", `List (List.map (fun s -> `String s) t.scopes)) ]
    else []
  in
  if c.queue = None && c.pools = [] && c.timeout = None && c.max_input_bytes = None then grants
  else (prefix ^ "resources", Policy.describe c) :: grants

let input_schema t schema =
  match metadata "x-" t with
  | [] -> schema
  | fields -> `Assoc (fields @ Yojson.Safe.Util.to_assoc schema)

let describe t =
  `Assoc
    ((match t.topic with None -> [] | Some d -> [ ("topic", Topic.describe d) ])
    @ (match t.subscription with
      | None -> []
      | Some (id, d) ->
          [ ("subscription", `Assoc [ ("name", `String id); ("topic", Topic.describe d) ]) ])
    @ (match t.emits with None -> [] | Some d -> [ ("emits", Topic.describe d) ])
    @ (match t.pipeline with
      | None -> []
      | Some steps -> [ ("pipeline", `List (List.map (fun s -> `String s) steps)) ])
    @ (match t.policy.webhook with
      | None -> []
      | Some w ->
          [
            ( "webhook",
              `Assoc [ ("header", `String w.header); ("secret_env", `String w.secret_env) ] );
          ])
    @ metadata "" t
    @ [
        ("name", `String t.name);
        ("operation_id", `String t.name);
        ("group", `String t.group);
        ("source", `String (label t.source));
        ("description", `String t.description);
        ("scope", `String (grants t));
        ("execution", `String (Policy.mode t.policy));
        ("mcp", `Bool (Policy.mcp t.policy));
        ("protocols", Policy.protocol_json t.policy);
        ("agent", `Bool t.policy.agent);
        ("approval", `Bool t.policy.approval);
        ("retry", `Int t.policy.retries);
        ("input", input_schema t t.input);
        ("output", t.output);
        ("errors", `List t.errors);
      ])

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
