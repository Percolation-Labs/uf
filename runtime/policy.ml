type exposure = Public | Internal | Http
type execution = Immediate | Stream | Durable | Scheduled | Workflow

type t = {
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
    exposure = Public;
    execution = Immediate;
    retries = 0;
    approval = false;
    steps = [];
    agent = false;
    idempotent = false;
  }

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
    (deferred p || (p.retries = 0 && (not p.approval) && not p.idempotent))
    "Approval, retry and idempotency require deferred execution";
  require (p.retries = 0 || p.idempotent) "Retries require an explicit idempotent handler"
