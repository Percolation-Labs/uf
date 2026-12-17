open Lwt.Syntax

let print j = print_endline (Yojson.Safe.to_string j)

let finish = function
  | Error msg ->
      prerr_endline msg;
      exit 1
  | Ok (Invoke.Value (_, j)) ->
      print j;
      Lwt.return_unit
  | Ok (Invoke.Items seq) ->
      Invoke.write
        (fun line ->
          print_string line;
          flush stdout;
          Lwt.return_unit)
        seq

let command argv =
  let token = Option.value (Sys.getenv_opt "UF_TOKEN") ~default:"" in
  let actor () =
    match Auth.jwt ~secret:(Sys.getenv "UF_SECRET") ~issuer:"uf-local" ~audience:"uf" token with
    | None -> raise (Remote.Rpc 401)
    | Some a -> a
  in
  let stdin () = In_channel.input_all In_channel.stdin in
  match argv with
  | [| _; "call"; name |] ->
      let who = actor () in
      let* entries = Registry.visible token who in
      let args = Yojson.Safe.from_string (stdin ()) in
      let* result =
        Invoke.call who entries name args (Sys.getenv_opt "UF_KEY") (Sys.getenv_opt "UF_AT")
      in
      finish result
  | [| _; "agent" |] ->
      let* result = Agent.run token (actor ()) (stdin ()) in
      finish result
  | [| _; "status"; id |] ->
      let who = actor () in
      let* entries = Registry.visible token who in
      let+ job = Jobs.status who entries id in
      print job
  | [| _; "worker"; mode |] ->
      let+ job = Jobs.worker (mode = "loop") in
      print job
  | [| _; ("approve" | "reject") as decision; id |] ->
      let+ receipt =
        Jobs.rpc "decide" [ ("ref", `String id); ("approve", `Bool (decision = "approve")) ]
      in
      print receipt
  | _ -> invalid_arg "Unknown local command"

let run argv =
  try Lwt_main.run (command argv) with
  | Remote.Rpc code ->
      Printf.eprintf "uf: request rejected (%d)\n" code;
      exit 1
  | _ ->
      prerr_endline "uf: execution failed";
      exit 1
