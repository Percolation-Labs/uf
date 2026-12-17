type request = { amount : int } [@@deriving yojson, jsonschema]
type receipt = { doubled : int } [@@deriving yojson, jsonschema]

let%mcp.tool (double [@mcp.description "Double a whole number of credits."]) :
    request -> (receipt, string) result =
 fun q ->
  if q.amount < 0 || q.amount > max_int / 2 then Error "Invalid amount"
  else Ok { doubled = q.amount * 2 }

let functions = [ ("quote:read", double) ]
