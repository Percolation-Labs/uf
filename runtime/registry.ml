open Operation
open Lwt.Syntax

let all token = Functions.uf_exports @ Mounted.functions token
let find entries name = List.find (fun t -> t.name = name) entries
let public entries = List.filter (fun t -> t.policy.exposure <> Internal) entries
let steps entries t = List.map (find entries) t.policy.steps
let required entries t = t :: steps entries t

let validate_step entries root name =
  let step = try find entries name with Not_found -> invalid_arg ("Unknown step " ^ name) in
  if
    step.policy.exposure <> Internal
    || not (Yojson.Safe.equal step.input root.input && Yojson.Safe.equal step.output root.input)
  then invalid_arg ("Expected internal step preserving the input schema: " ^ name)

let validate entries =
  let names = List.map (fun t -> t.name) entries in
  if names = [] || List.sort_uniq compare names <> List.sort compare names then
    failwith "Empty registry or duplicate operation_id";
  List.iter
    (fun t ->
      if
        String.trim t.group = ""
        || String.trim t.description = ""
        || t.scope = "" || String.contains t.scope ' '
      then invalid_arg "Expected a group, description and one scope";
      Policy.validate t.policy;
      if t.policy.execution = Stream <> Option.is_some t.stream then
        invalid_arg "Invalid stream declaration";
      if Policy.deferred t.policy && not Page.durable then
        invalid_arg "Enable durable in uf.json and install platform.sql";
      List.iter (validate_step entries t) t.policy.steps)
    entries

let visible token (actor : Auth.actor) =
  let entries = all token in
  let* grants =
    if Mounted.base = "" then Lwt.return_none
    else
      let+ doc =
        if Page.durable then Remote.service Mounted.base "access" [ ("who", `String actor.subject) ]
        else Remote.call Mounted.base token "capabilities" (`Assoc [])
      in
      Some doc
  in
  let allowed t =
    List.mem t.scope actor.scopes
    &&
    match grants with
    | None -> true
    | Some doc -> Yojson.Safe.Util.member t.name doc = `String t.scope
  in
  Lwt.return (List.filter (fun t -> List.for_all allowed (required entries t)) (public entries))
