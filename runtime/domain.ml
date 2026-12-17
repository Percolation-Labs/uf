open Yojson.Safe.Util

type failure = Invalid of string | Rejected of Yojson.Safe.t

let body = function
  | Invalid msg -> `Assoc [ ("error", `String msg) ]
  | Rejected detail -> `Assoc [ ("error", detail) ]

let render = function Invalid msg -> msg | Rejected _ as err -> Yojson.Safe.to_string (body err)

let reject = function
  | `String code | `List [ `String code ] -> Rejected (`Assoc [ ("code", `String code) ])
  | `List [ `String code; details ] ->
      Rejected (`Assoc [ ("code", `String code); ("details", details) ])
  | _ -> invalid_arg "Expected an error constructor with at most one argument"

let obj fields =
  `Assoc
    [
      ("type", `String "object");
      ("properties", `Assoc fields);
      ("required", `List (List.map (fun (k, _) -> `String k) fields));
      ("additionalProperties", `Bool false);
    ]

let cases schema =
  let case name fields = obj (("code", `Assoc [ ("const", name) ]) :: fields) in
  match (member "enum" schema, member "anyOf" schema) with
  | `List names, _ -> List.map (fun name -> case name []) names
  | _, `List variants ->
      List.map
        (fun v ->
          match member "prefixItems" v |> to_list with
          | [ tag ] -> case (member "const" tag) []
          | [ tag; detail ] -> case (member "const" tag) [ ("details", detail) ]
          | _ -> invalid_arg "Error constructors take at most one payload")
        variants
  | _ -> invalid_arg "Expected an OCaml variant for the error type"

let schema cases =
  obj [ ("error", `Assoc [ ("oneOf", `List (`Assoc [ ("type", `String "string") ] :: cases)) ]) ]
