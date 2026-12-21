open Yojson.Safe.Util
open Operation

let node root entries (task : Workflow.task) =
  if (not (List.mem task.op root.policy.steps)) || String.length task.key > 128 then
    invalid_arg "Unregistered workflow task";
  let op = Registry.find entries task.op in
  `Assoc
    [
      ("node", `String task.key);
      ("op", `String op.name);
      ("queue", `String (Policy.queue_name op.policy.context));
      ("traceparent", Trace.capture ());
      ("input", task.input);
      ("bucket", `String task.group);
      ("width", `Int task.width);
      ("retry", `Int op.policy.retries);
      ("deps", `List (List.map (fun key -> `String key) task.deps));
    ]

let advance entries root job plan =
  let input = member "input" job and previous = member "previous" job |> to_assoc in
  match plan input previous with
  | Workflow.Schedule tasks ->
      ( "expand",
        `Assoc
          [ ("revision", member "step" job); ("tasks", `List (List.map (node root entries) tasks)) ]
      )
  | Complete value ->
      if Result.is_error (Mcp_kit.Schema.validate root.output value) then ("invalid_output", `Null)
      else ("done", value)
  | Failed Rejected -> ("rejected_input", `Null)
  | Failed Exhausted -> ("exhausted", `Null)
  | Failed Output_limit -> ("output_limit", `Null)
  | Failed Lease_expired -> ("lease_expired", `Null)

let diagram tasks =
  let buf = Buffer.create 256 in
  let id s = String.map (function '.' -> '_' | x -> x) s in
  let field k row = member k row |> to_string in
  let label s =
    String.map
      (function ('a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-' | '_') as c -> c | _ -> '_')
      s
  in
  Buffer.add_string buf "flowchart LR\n";
  List.iter
    (fun row ->
      let key = id (field "node" row) in
      Printf.bprintf buf "  %s[\"%s · %s\"]\n" key
        (label (field "operation" row))
        (label (field "state" row));
      List.iter
        (fun dep -> Printf.bprintf buf "  %s --> %s\n" (id (to_string dep)) key)
        (member "depends_on" row |> to_list))
    tasks;
  Buffer.contents buf
