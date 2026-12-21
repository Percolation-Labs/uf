open Operation
open Lwt.Syntax

let find entries name = List.find (fun t -> t.name = name) entries
let public entries = List.filter (fun t -> t.policy.exposure <> Internal) entries
let for_protocol protocol entries = List.filter (fun t -> Policy.allows protocol t.policy) entries
let steps entries t = List.map (find entries) t.policy.steps

let required entries t =
  (t :: steps entries t)
  @ match t.emits with None -> [] | Some topic -> [ Event_registry.publisher entries topic ]

let all token =
  let entries = Functions.uf_exports @ Mounted.functions token in
  List.map
    (fun t ->
      if t.policy.steps = [] && t.emits = None then t
      else
        let scopes =
          try
            required entries t
            |> List.concat_map (fun op -> op.scopes)
            |> List.sort_uniq String.compare
          with Not_found -> invalid_arg "Unknown workflow step"
        in
        { t with scopes })
    entries

let validate_step entries root name =
  let step = try find entries name with Not_found -> invalid_arg ("Unknown step " ^ name) in
  if
    step.policy.exposure <> Internal
    || step.policy.execution <> Immediate
    || Option.is_none root.plan
       && not (Yojson.Safe.equal step.input root.input && Yojson.Safe.equal step.output root.input)
  then invalid_arg ("Expected internal step (legacy chains must preserve the input schema): " ^ name)

let validate entries =
  Event_registry.validate entries;
  let names = List.map (fun t -> t.name) entries in
  if names = [] || List.sort_uniq compare names <> List.sort compare names then
    failwith "Empty registry or duplicate operation_id";
  List.iter
    (fun t ->
      if String.trim t.group = "" || String.trim t.description = "" || t.scopes = [] then
        invalid_arg "Expected a group, description and at least one scope";
      if
        Option.is_none t.plan && t.policy.steps <> []
        && List.exists
             (fun step ->
               Policy.queue_name step.policy.context <> Policy.queue_name t.policy.context)
             (steps entries t)
      then
        invalid_arg
          "Legacy workflow steps must share the root queue; use let%workflow for cross-queue tasks";
      Policy.validate ~subscription:(Option.is_some t.subscription) t.policy;
      if t.policy.execution = Stream <> Option.is_some t.stream then
        invalid_arg "Invalid stream declaration";
      if Policy.deferred t.policy && not Page.durable then
        invalid_arg "Enable durable in uf.json and install platform.sql";
      if Option.is_none t.plan && List.exists (fun op -> op.policy.retries > 0) (steps entries t)
      then invalid_arg "Legacy chains configure retries on the workflow";
      List.iter (validate_step entries t) t.policy.steps)
    entries

(* Compare resolved declarations, including private workflow steps, before serving. *)
let snapshot entries =
  let entry t =
    let p = t.policy in
    let exposure =
      match p.exposure with Public -> "public" | Http -> "http" | Internal -> "internal"
    in
    `List
      [
        `String t.name;
        `String t.scope;
        `String exposure;
        Policy.protocol_json p;
        `String (Policy.mode p);
        `Bool p.approval;
        `Bool p.idempotent;
        `Bool p.agent;
        `Int p.retries;
        `List (List.map (fun s -> `String s) p.steps);
        Policy.describe p.context;
        (match t.topic with None -> `Null | Some d -> Topic.describe d);
        (match t.subscription with
        | None -> `Null
        | Some (id, d) -> `List [ `String id; Topic.describe d ]);
        (match t.emits with None -> `Null | Some d -> Topic.describe d);
        (match t.pipeline with
        | None -> `Null
        | Some steps -> `List (List.map (fun s -> `String s) steps));
      ]
  in
  Yojson.Safe.to_string (`List (List.map entry entries))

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
    List.for_all (fun s -> List.mem s actor.scopes) t.scopes
    &&
    match grants with
    | None -> true
    | Some doc -> Yojson.Safe.Util.member t.name doc = `String t.scope
  in
  Lwt.return (List.filter (fun t -> List.for_all allowed (required entries t)) (public entries))
