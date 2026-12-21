type descriptor = { name : string; version : int; schema : Yojson.Safe.t }

type 'a t = {
  contract : descriptor;
  encode : 'a -> Yojson.Safe.t;
  decode : Yojson.Safe.t -> ('a, string) result;
}

let make ~name ~version ~schema encode decode =
  let valid = function 'a' .. 'z' | '0' .. '9' | '.' | '-' | '_' -> true | _ -> false in
  if
    name = ""
    || String.length name > 128
    || (not (String.for_all valid name))
    || version < 1
    || Yojson.Safe.Util.member "type" schema <> `String "object"
  then invalid_arg "Topic requires a stable name, positive version and record schema";
  { contract = { name; version; schema }; encode; decode }

let descriptor t = t.contract

let describe t =
  `Assoc [ ("name", `String t.name); ("version", `Int t.version); ("schema", t.schema) ]

let encode t = t.encode
let decode t = t.decode

type receipt = { event_id : string; topic : string; version : int; position : string }
[@@deriving yojson, jsonschema]
