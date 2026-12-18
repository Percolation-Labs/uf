type exposure = Security.exposure = Public | Http | Internal

type context = {
  security : Security.t;
  pools : Pool.t list;
  timeout : int option;
  max_input_bytes : int option;
}

let empty = { security = Security.empty; pools = []; timeout = None; max_input_bytes = None }
let security security = { empty with security }

let pool (p : Pool.t) =
  { empty with pools = [ p ]; timeout = Some p.timeout; max_input_bytes = Some p.max_input_bytes }

let create ~security ~pool:p = { (pool p) with security }
let tighter a b = match (a, b) with None, x | x, None -> x | Some x, Some y -> Some (min x y)

let combine a b =
  let pools =
    List.fold_left (fun acc p -> if List.memq p acc then acc else acc @ [ p ]) a.pools b.pools
  in
  {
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
    :: (field "timeout_seconds" c.timeout @ field "max_input_bytes" c.max_input_bytes))

type execution = Immediate | Stream | Durable | Scheduled | Workflow

type t = {
  context : context;
  exposure : exposure;
  execution : execution;
  retries : int;
  approval : bool;
  steps : string list;
  agent : bool;
  idempotent : bool;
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
  }

let apply context exposure p =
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
let mcp p = p.exposure = Public && p.execution <> Stream

let mode p =
  match p.execution with
  | Immediate -> "immediate"
  | Stream -> "stream"
  | Durable -> "durable"
  | Scheduled -> "scheduled"
  | Workflow -> "workflow"

let validate p =
  let require ok msg = if not ok then invalid_arg msg in
  require (p.retries >= 0 && p.retries <= 10) "retry must be between 0 and 10";
  require (p.steps <> [] = (p.execution = Workflow)) "Only workflows take a nonempty steps list";
  require (p.exposure <> Internal || p.execution = Immediate) "Internal steps must be immediate";
  require
    ((not p.agent) || (p.exposure = Public && p.execution = Immediate))
    "Agents require public immediate tools";
  require
    (deferred p
    || ((not p.approval) && (p.exposure = Internal || (p.retries = 0 && not p.idempotent))))
    "Approval requires deferred execution. Retries require deferred execution or internal steps.";
  require (p.retries = 0 || p.idempotent) "Retries require an explicit idempotent handler"
