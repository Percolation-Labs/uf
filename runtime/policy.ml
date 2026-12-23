type exposure = Security.exposure = Public | Http | Internal
type protocol = Http | Mcp | Grpc

let all_protocols = [ Http; Mcp; Grpc ]
let protocol_name = function Http -> "http" | Mcp -> "mcp" | Grpc -> "grpc"

type context = {
  queue : string option;
  protocols : protocol list;
  security : Security.t;
  pools : Pool.t list;
  timeout : int option;
  max_input_bytes : int option;
}

let empty =
  {
    queue = None;
    protocols = all_protocols;
    security = Security.empty;
    pools = [];
    timeout = None;
    max_input_bytes = None;
  }

let valid_queue name =
  String.length name > 0
  && String.length name <= 64
  && String.for_all (function 'a' .. 'z' | '0' .. '9' | '-' | '_' | '.' -> true | _ -> false) name

let queue name =
  if not (valid_queue name) then invalid_arg "Invalid worker queue";
  { empty with queue = Some name }

let queue_name context = Option.value context.queue ~default:"default"
let security security = { empty with security }
let protocols protocols = { empty with protocols = List.sort_uniq compare protocols }

let pool (p : Pool.t) =
  { empty with pools = [ p ]; timeout = Some p.timeout; max_input_bytes = Some p.max_input_bytes }

let create ~security ~pool:p = { (pool p) with security }
let tighter a b = match (a, b) with None, x | x, None -> x | Some x, Some y -> Some (min x y)

let combine a b =
  let pools =
    List.fold_left (fun acc p -> if List.memq p acc then acc else acc @ [ p ]) a.pools b.pools
  in
  {
    queue = (match b.queue with Some _ -> b.queue | None -> a.queue);
    protocols = List.filter (fun protocol -> List.mem protocol b.protocols) a.protocols;
    security = Security.restrict a.security b.security;
    pools;
    timeout = tighter a.timeout b.timeout;
    max_input_bytes = tighter a.max_input_bytes b.max_input_bytes;
  }

let refine ~timeout ~max_input_bytes context =
  let limit label ceiling inherited = function
    | None -> inherited
    | Some n -> Some (Pool.check label (Option.value inherited ~default:ceiling) n)
  in
  {
    context with
    timeout = limit "timeout" (int_of_float Limits.deadline) context.timeout timeout;
    max_input_bytes =
      limit "max_input_bytes" Limits.request_bytes context.max_input_bytes max_input_bytes;
  }

let describe c =
  let field key = function None -> [] | Some n -> [ (key, `Int n) ] in
  `Assoc
    (("pools", `List (List.map Pool.describe c.pools))
    :: (field "timeout_seconds" c.timeout
       @ field "max_input_bytes" c.max_input_bytes
       @ match c.queue with None -> [] | Some name -> [ ("queue", `String name) ]))

type execution = Immediate | Stream | Durable | Scheduled | Workflow
type webhook = { header : string; secret_env : string }

type t = {
  context : context;
  exposure : exposure;
  execution : execution;
  retries : int;
  approval : bool;
  steps : string list;
  agent : bool;
  idempotent : bool;
  webhook : webhook option;
}

let default =
  {
    context = empty;
    exposure = Public;
    execution = Immediate;
    retries = 0;
    approval = false;
    steps = [];
    agent = false;
    idempotent = false;
    webhook = None;
  }

let apply context (exposure : exposure option) p =
  let inherited = context.security.exposure in
  let exposure =
    match exposure with
    | None -> inherited
    | Some requested ->
        (match (inherited, requested) with
        | Internal, (Http | Public) | Http, Public -> invalid_arg "Cannot widen inherited exposure"
        | _ -> ());
        requested
  in
  { p with context; exposure }

let deferred p = match p.execution with Durable | Scheduled | Workflow -> true | _ -> false

let allows protocol p =
  p.exposure <> Internal
  && List.mem protocol p.context.protocols
  && (protocol <> Mcp || p.exposure = Public)
  && (protocol = Http || p.execution <> Stream)

let published p = List.filter (fun protocol -> allows protocol p) all_protocols

let protocol_json p =
  `List (List.map (fun protocol -> `String (protocol_name protocol)) (published p))

let mcp p = allows Mcp p

let mode p =
  match p.execution with
  | Immediate -> "immediate"
  | Stream -> "stream"
  | Durable -> "durable"
  | Scheduled -> "scheduled"
  | Workflow -> "workflow"

let validate ?(subscription = false) p =
  let require ok msg = if not ok then invalid_arg msg in
  require (p.retries >= 0 && p.retries <= 10) "retry must be between 0 and 10";
  require (p.steps <> [] = (p.execution = Workflow)) "Only workflows take a nonempty steps list";
  require
    (p.exposure <> Internal || p.execution = Immediate || (subscription && p.execution = Durable))
    "Internal steps must be immediate";
  require
    ((not p.agent) || (mcp p && p.execution = Immediate))
    "Agents require public immediate tools";
  require
    (deferred p
    || ((not p.approval) && (p.exposure = Internal || (p.retries = 0 && not p.idempotent))))
    "Approval requires deferred execution. Retries require deferred execution or internal steps.";
  require (p.retries = 0 || p.idempotent) "Retries require an explicit idempotent handler";
  match p.webhook with
  | None -> ()
  | Some w ->
      require (allows Http p) "Webhooks require HTTP exposure";
      require (String.trim w.header <> "" && String.trim w.secret_env <> "")
        "Webhook requires nonempty header and secret_env"
