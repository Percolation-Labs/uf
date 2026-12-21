open Operation

let topics entries = List.filter (fun t -> Option.is_some t.topic) entries

let publisher entries (topic : Topic.descriptor) =
  List.find (fun t -> t.topic = Some topic) (topics entries)

let validate entries =
  let declarations = topics entries in
  let names = List.map (fun t -> (Option.get t.topic).Topic.name) declarations in
  if List.length names <> List.length (List.sort_uniq compare names) then
    invalid_arg "Declare one version of each topic per build";
  let subscriptions = List.filter (fun t -> Option.is_some t.subscription) entries in
  let names = List.map (fun t -> fst (Option.get t.subscription)) subscriptions in
  if List.length names <> List.length (List.sort_uniq compare names) then
    invalid_arg "Duplicate subscription name";
  List.iter
    (fun t ->
      if (t.topic <> None || t.subscription <> None || t.emits <> None) && not Page.durable then
        invalid_arg "Topics require durable storage";
      match (t.subscription, t.emits) with
      | None, Some _ -> invalid_arg "Emit requires a subscribed durable function"
      | None, None -> ()
      | Some (name, source), output ->
          if
            String.length name > 128
            || not
                 (String.for_all
                    (function 'a' .. 'z' | '0' .. '9' | '.' | '_' | '-' -> true | _ -> false)
                    name)
          then invalid_arg "Invalid subscription name";
          if t.policy.execution <> Durable || t.policy.steps <> [] || t.policy.approval then
            invalid_arg "Subscribe requires Durable execution without steps or approval";
          let check ?(nested = false) topic schema =
            ignore (try publisher entries topic with Not_found -> invalid_arg "Undeclared topic");
            let expected =
              if nested then Contract.without_nested_dialect topic.Topic.schema
              else topic.Topic.schema
            in
            if not (Yojson.Safe.equal expected schema) then invalid_arg "Topic schema mismatch"
          in
          check source t.input;
          let schema =
            match t.pipeline with
            | None -> t.output
            | Some _ ->
                Yojson.Safe.Util.(
                  member "properties" t.output |> member "outputs" |> member "items")
          in
          Option.iter (fun topic -> check ~nested:(Option.is_some t.pipeline) topic schema) output)
    entries;
  let rec walk seen name =
    if List.mem name seen then invalid_arg "Cyclic topic emissions";
    List.iter
      (fun t ->
        match (t.subscription, t.emits) with
        | Some (_, source), Some target when source.name = name -> walk (name :: seen) target.name
        | _ -> ())
      subscriptions
  in
  List.iter (fun t -> walk [] (Option.get t.topic).name) declarations
