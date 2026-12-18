open Lwt.Syntax
open Operation

type response = Value of int * json | Items of ((string -> unit Lwt.t) -> unit Lwt.t)

let rec write emit items =
  let* item = Limits.pull items in
  match item with
  | Seq.Nil -> Lwt.return_unit
  | Seq.Cons (json, rest) ->
      let* () = emit (Yojson.Safe.to_string json ^ "\n") in
      let* () = Lwt.pause () in
      write emit rest

let call actor entries name args key at =
  let t = try Registry.find entries name with Not_found -> raise (Remote.Rpc 403) in
  let context = t.policy.context in
  Budget.run ~stream:(Option.is_some t.stream) context args (fun () ->
      let+ result =
        Trace.span name (Policy.mode t.policy) Result.is_ok (fun () ->
            if Result.is_error (Mcp_kit.Schema.validate_input t.input args) then
              Lwt.return (Error (Domain.Invalid "Invalid arguments"))
            else if Policy.deferred t.policy then
              let+ receipt = Jobs.submit actor t args key at in
              Ok (Value (202, receipt))
            else
              match t.stream with
              | None ->
                  let+ result = invoke t args in
                  Result.map (fun j -> Value (200, j)) result
              | Some stream ->
                  let check item =
                    if Result.is_error (Mcp_kit.Schema.validate t.output item) then
                      raise (Remote.Rpc 502)
                    else item
                  in
                  let+ result = stream args in
                  Result.map
                    (fun items ->
                      Items
                        (fun emit ->
                          Budget.timed context (fun () -> write emit (Seq.map check items))))
                    result)
      in
      (* Transfer the lease only after all asynchronous setup, including tracing. *)
      Result.map (function Items send -> Items (Limits.retain send) | Value _ as v -> v) result)
