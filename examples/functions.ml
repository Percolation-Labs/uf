type request = { total : int; people : int } [@@deriving yojson, jsonschema]
type receipt = { each : int; remainder : int } [@@deriving yojson, jsonschema]

let%mcp.tool (split [@mcp.description "Split whole credits evenly and report the remainder."]) :
    request -> (receipt, string) result =
 fun q ->
  if q.total < 0 || q.people <= 0 then
    Error "Expected nonnegative credits and a positive group size"
  else Ok { each = q.total / q.people; remainder = q.total mod q.people }

let functions = [ ("quote:read", split) ]
