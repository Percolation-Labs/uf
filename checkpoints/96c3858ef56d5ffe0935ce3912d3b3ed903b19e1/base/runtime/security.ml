type exposure = Public | Http | Internal
type t = { grants : string list; exposure : exposure }

let empty = { grants = []; exposure = Public }
let valid s = s <> "" && String.for_all (fun c -> c >= '!' && c <= '~' && c <> '"' && c <> '\\') s

let require ?(exposure = Public) grants =
  if grants = [] || not (List.for_all valid grants) then
    invalid_arg "Expected nonempty individual grants without whitespace";
  { grants = List.sort_uniq String.compare grants; exposure }

let restrict parent child =
  let exposure =
    match (parent.exposure, child.exposure) with
    | Internal, _ | _, Internal -> Internal
    | Http, _ | _, Http -> Http
    | _ -> Public
  in
  { grants = List.sort_uniq String.compare (parent.grants @ child.grants); exposure }

let scope security extra =
  let grants =
    if extra = "" then security.grants else (restrict security (require [ extra ])).grants
  in
  if grants = [] then invalid_arg "Expected one nonempty [@@scope] or an inherited grant";
  String.concat " " grants
