open Operation

let manifest () =
  let entries = Registry.all "" in
  Registry.validate entries;
  let topics =
    Event_registry.topics entries
    |> List.map (fun t ->
        `Assoc
          [
            ("topic", Topic.describe (Option.get t.topic));
            ("publisher", `String t.name);
            ("scope", `String t.scope);
          ])
  in
  let subscriptions =
    List.filter_map
      (fun t ->
        Option.map
          (fun (name, topic) ->
            `Assoc
              [
                ("name", `String name);
                ("topic", Topic.describe topic);
                ("operation", `String t.name);
                ("queue", `String (Policy.queue_name t.policy.context));
                ("required", Jobs.required t);
                ("retry", `Int t.policy.retries);
                ("batch", `Bool (Option.is_some t.pipeline));
                ( "pipeline",
                  match t.pipeline with
                  | None -> `Null
                  | Some steps -> `List (List.map (fun s -> `String s) steps) );
                ("emits", match t.emits with None -> `Null | Some d -> Topic.describe d);
              ])
          t.subscription)
      entries
  in
  `Assoc
    [
      ("build", `String Page.build); ("topics", `List topics); ("subscriptions", `List subscriptions);
    ]

let activate subject =
  if String.trim subject = "" then invalid_arg "Expected consumer subject";
  Jobs.rpc "activate" [ ("manifest", manifest ()); ("subject", `String subject) ]

let list () = Jobs.rpc "subscriptions" []
let resolve id retry = Jobs.rpc "resolve" [ ("ref", `String id); ("retry", `Bool retry) ]
