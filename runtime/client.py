"""Generate a standalone OCaml client from the same schema as the adapters."""

import re

SCALARS = {"integer": "int", "number": "float", "boolean": "bool", "string": "string"}


def constructor(value):
    if not re.fullmatch("[A-Z][a-zA-Z0-9_]*", value):
        raise SystemExit("Invalid variant constructor")
    return value


def define(name, node, lines, ident):
    kind = node.get("type")
    if "enum" in node:
        cases = " | ".join(map(constructor, node["enum"]))
        lines.append(f"""type {name} = {cases} [@@deriving yojson]
let {name}_to_yojson x = match {name}_to_yojson x with
  | `List [tag] -> tag | _ -> invalid_arg "Invalid enum"
let {name}_of_yojson x = {name}_of_yojson (`List [x])""")
        return name
    if kind in SCALARS:
        return SCALARS[kind]
    if kind == "array":
        return define(name + "_item", node["items"], lines, ident) + " list"
    if kind != "object":
        raise SystemExit(
            f"Unsupported contract at {name}. Use records, lists, scalars or nullary enums."
        )
    fields = []
    for key, prop in node["properties"].items():
        ty = define(name + "_" + ident(key), prop, lines, ident)
        if key not in node["required"]:
            ty += " option [@default None]"
        fields.append(f"{key} : {ty}")
    lines.append(f"type {name} = {{ " + "; ".join(fields) + " } [@@deriving yojson]")
    return name


def errors(name, cases, lines, ident):
    tags = []
    for i, case in enumerate(cases):
        fields = case["properties"]
        tag = constructor(fields["code"]["const"])
        if "details" in fields:
            tag += " of " + define(f"{name}_detail_{i}", fields["details"], lines, ident)
        tags.append(tag)
    lines.append(f"""type {name}_error = {" | ".join(tags)} [@@deriving yojson]
let {name}_decode status raw =
  match status,raw with
  | 200,value -> Result.map_error (fun msg -> `Decode msg) ({name}_output_of_yojson value)
  | 422,`Assoc [("error",`Assoc fields)] ->
      let args = match List.assoc_opt "details" fields with Some x -> [x] | None -> [] in
      (match List.assoc_opt "code" fields with
       | Some code -> (match {name}_error_of_yojson (`List (code :: args)) with
         | Ok err -> Error (`Domain err) | Error msg -> Error (`Decode msg))
       | None -> Error (`Decode "Missing error code"))
  | code,_ -> Error (`Http (code,raw))""")


def generate(entries, ident):
    if any(t["execution"] not in {"immediate", "stream"} for t in entries):
        yield "type uf_receipt = { run_id : string; state : string } [@@deriving yojson]"
    for t in entries:
        name = ident(t["name"])
        if name == "mcp":
            raise SystemExit("mcp is a reserved route")
        lines = []
        for kind in ("input", "output"):
            if t[kind].get("type") != "object":
                raise SystemExit("Operations require input and output records")
            define(f"{name}_{kind}", t[kind], lines, ident)
        mode = t["execution"]
        if t["errors"]:
            if mode != "immediate":
                raise SystemExit("Typed business errors currently require immediate execution")
            errors(name, t["errors"], lines, ident)
        yield from lines
        if mode == "stream":
            yield f"""let {name} ~stream q =
  stream "/{name}" ({name}_input_to_yojson q) {name}_output_of_yojson"""
        elif mode != "immediate":
            at = "~at " if mode == "scheduled" else ""
            yield f"""let {name} ~submit ~key {at}q =
  let open Lwt.Syntax in
  let+ raw=submit ~key {at}"/{name}" ({name}_input_to_yojson q) in
  uf_receipt_of_yojson raw"""
        else:
            result = (
                f"let status,body = raw in {name}_decode status body"
                if t["errors"]
                else f"{name}_output_of_yojson raw"
            )
            yield f"""let {name} ~post q =
  let open Lwt.Syntax in
  let+ raw = post "/{name}" ({name}_input_to_yojson q) in
  {result}"""
