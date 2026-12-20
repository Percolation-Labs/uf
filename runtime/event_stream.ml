type 'a t = {
  source : Topic.descriptor;
  layout : string list;
  run : Yojson.Safe.t -> ('a list, string) result;
}

type sink = {
  source : Topic.descriptor;
  target : Topic.descriptor;
  layout : string list;
  evaluate : Yojson.Safe.t -> (Yojson.Safe.t list, string) result;
}

exception Limit of string

let max_items = 128
let max_bytes = 65536

let from topic =
  {
    source = Topic.descriptor topic;
    layout = [ "from" ];
    run = (fun input -> Result.map (fun value -> [ value ]) (Topic.decode topic input));
  }

let bounded_map f values =
  let count = ref 0 in
  let rec append acc = function
    | [] -> acc
    | value :: rest ->
        incr count;
        if !count > max_items then raise (Limit "Pipeline fan-out exceeds 128 values");
        append (value :: acc) rest
  in
  List.rev (List.fold_left (fun acc value -> append acc (f value)) [] values)

let transform label f (stream : 'a t) =
  {
    source = stream.source;
    layout = stream.layout @ [ label ];
    run = (fun input -> Result.map (bounded_map f) (stream.run input));
  }

let map f = transform "map" (fun value -> [ f value ])
let filter f = transform "filter" (fun value -> if f value then [ value ] else [])
let filter_map f = transform "filter_map" (fun value -> Option.to_list (f value))
let flat_map f = transform "flat_map" f

let publish topic (stream : 'a t) =
  {
    source = stream.source;
    target = Topic.descriptor topic;
    layout = stream.layout @ [ "publish" ];
    evaluate = (fun input -> Result.map (List.map (Topic.encode topic)) (stream.run input));
  }

let preview sink input =
  let valid schema value = Result.is_ok (Mcp_kit.Schema.validate_input schema value) in
  try
    if not (valid sink.source.schema input) then Error "Invalid pipeline input"
    else
      Result.bind (sink.evaluate input) (fun outputs ->
          let total = ref 0 in
          List.iter
            (fun value ->
              if not (valid sink.target.schema value) then raise (Limit "Invalid pipeline output");
              let bytes = String.length (Yojson.Safe.to_string value) in
              if bytes > 8192 then raise (Limit "Pipeline output exceeds 8 KiB");
              total := !total + bytes;
              if !total > max_bytes then raise (Limit "Pipeline outputs exceed 64 KiB"))
            outputs;
          Ok outputs)
  with
  | Limit message -> Error message
  | _ -> Error "Pipeline callback failed"

let operation ~name ~subscription ~description ~scope ~policy sink =
  let output =
    Contract.object_schema
      [
        ( "outputs",
          `Assoc
            [
              ("type", `String "array");
              ("items", Contract.without_nested_dialect sink.target.schema);
              ("maxItems", `Int max_items);
            ] );
      ]
  in
  let policy = { policy with Policy.execution = Durable; exposure = Internal; idempotent = true } in
  let entry =
    Operation.make ~name ~description ~scope ~policy ~group:"Pipelines" ~input:sink.source.schema
      ~output Result.ok Fun.id
      (Operation.sync (fun input ->
           preview sink input
           |> Result.map (fun values -> `Assoc [ ("outputs", `List values) ])
           |> Result.map_error (fun reason -> Domain.Invalid reason)))
  in
  {
    entry with
    subscription = Some (subscription, sink.source);
    emits = Some sink.target;
    pipeline = Some sink.layout;
  }
