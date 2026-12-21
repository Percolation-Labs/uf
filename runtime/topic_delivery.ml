type t = { event_id : string; topic : Topic.descriptor; subscription : string }

let context : t Lwt.key = Lwt.new_key ()
let current () = Lwt.get context

let identity s =
  String.length s > 0 && String.length s <= 128 && String.for_all (fun c -> c >= '!' && c <= '~') s

let of_job ~subscription job =
  let open Yojson.Safe.Util in
  let metadata = match member "context" job with `Null -> `Assoc [] | value -> value in
  match (member "delivery" metadata, subscription) with
  | `Null, _ -> None
  | `String event_id, Some (name, topic)
    when identity event_id
         && member "topic" metadata = `String topic.Topic.name
         && member "subscription" metadata = `String name ->
      Some { event_id; topic; subscription = name }
  | _ -> invalid_arg "Invalid topic delivery context"

let with_job ~subscription job work = Lwt.with_value context (of_job ~subscription job) work
