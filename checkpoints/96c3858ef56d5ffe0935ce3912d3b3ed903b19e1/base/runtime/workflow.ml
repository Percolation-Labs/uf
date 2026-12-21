(* Pure wiring. The planner only reads checkpoints and proposes ready calls. *)
type json = Yojson.Safe.t
type failure = Rejected | Exhausted | Lease_expired | Output_limit
type 'a progress = Pending | Ready of ('a, failure) result

type task = {
  key : string;
  op : string;
  input : json;
  deps : string list;
  group : string;
  width : int;
}

type state = {
  previous : (string * json) list;
  mutable seen : string list;
  mutable next : task list;
}

type cursor = { state : state; path : string; deps : string list; group : string; width : int }
type 'a t = cursor -> 'a progress * string list
type plan = Schedule of task list | Complete of json | Failed of failure

let return value c = (Ready (Ok value), c.deps)
let child c suffix = { c with path = c.path ^ "." ^ suffix }

let ( let* ) m f c =
  match m (child c "0") with
  | Ready (Ok x), deps -> f x { (child c "1") with deps }
  | Ready (Error e), deps -> (Ready (Error e), deps)
  | Pending, _ -> (Pending, [])

let both a b c =
  let x, left = a (child c "0") in
  let y, right = b (child c "1") in
  let deps = List.sort_uniq String.compare (left @ right) in
  match (x, y) with
  | Pending, _ | _, Pending -> (Pending, [])
  | Ready (Error e), _ | _, Ready (Error e) -> (Ready (Error e), deps)
  | Ready (Ok x), Ready (Ok y) -> (Ready (Ok (x, y)), deps)

let ( and* ) = both

let recover m ~with_ c =
  match m (child c "0") with
  | Ready (Error e), deps -> with_ e { (child c "1") with deps }
  | other -> other

let attempt m c =
  match m c with Pending, _ -> (Pending, []) | Ready r, deps -> (Ready (Ok r), deps)

let map ~concurrency f items c =
  if concurrency < 1 || concurrency > 32 || c.group <> "" || List.length items > 128 then
    invalid_arg "Invalid or nested workflow map";
  let run i x =
    let branch = child c (string_of_int i) in
    f x { branch with group = c.path; width = concurrency }
  in
  let results = List.mapi run items in
  let join ((value, parents) : _ progress * _) (values, deps) =
    let all = parents @ deps in
    match (value, values) with
    | Pending, _ | _, Pending -> (Pending, [])
    | Ready (Error e), _ | _, Ready (Error e) -> (Ready (Error e), all)
    | Ready (Ok v), Ready (Ok vs) -> (Ready (Ok (v :: vs)), all)
  in
  if results = [] then return [] c else List.fold_right join results (Ready (Ok []), [])

let collect ~concurrency f = map ~concurrency (fun x -> attempt (f x))

let failure = function
  | "rejected_input" -> Rejected
  | "exception" -> Exhausted
  | "lease_expired" -> Lease_expired
  | "output_limit" -> Output_limit
  | _ -> invalid_arg "Unknown task failure"

let task op encode decode x c =
  let open Yojson.Safe.Util in
  let key = c.path and input = encode x in
  let deps = List.sort_uniq String.compare c.deps in
  let st = c.state in
  if List.length st.seen >= 128 || List.mem key st.seen then invalid_arg "Workflow task limit";
  st.seen <- key :: st.seen;
  match List.assoc_opt key st.previous with
  | None ->
      st.next <- { key; op; input; deps; group = c.group; width = c.width } :: st.next;
      (Pending, [])
  | Some row -> (
      if
        member "op" row <> `String op
        || (not (Yojson.Safe.equal input (member "input" row)))
        || member "deps" row <> `List (List.map (fun s -> `String s) deps)
        || member "bucket" row <> `String c.group
        || member "width" row <> `Int c.width
      then invalid_arg "Workflow diverged from its checkpoints";
      match member "state" row with
      | `String "succeeded" -> (Ready (Ok (Result.get_ok (decode (member "result" row)))), [ key ])
      | `String "failed" -> (Ready (Error (failure (member "failure" row |> to_string))), [ key ])
      | `String ("queued" | "running") -> (Pending, [])
      | _ -> invalid_arg "Invalid checkpoint")

let plan encode previous m =
  let state = { previous; seen = []; next = [] } in
  let outcome, _ = m { state; path = "n"; deps = []; group = ""; width = 1 } in
  if List.exists (fun (k, _) -> not (List.mem k state.seen)) previous then
    invalid_arg "Workflow lost a checkpoint";
  match outcome with
  | Pending -> Schedule (List.rev state.next)
  | Ready (Ok x) -> Complete (encode x)
  | Ready (Error e) -> Failed e
