open Common
open Arguments

let execute ?(changes = []) args =
  let environment = env (changes @ Config.credentials ()) in
  Unix.execve server (argv ("uf" :: args)) environment

let call name flags body =
  ignore (Config.bearer ());
  let changes =
    [ ("UF_KEY", List.assoc_opt "--key" flags); ("UF_AT", List.assoc_opt "--at" flags) ]
  in
  Option.iter (fun data -> with_input data (fun fd -> Unix.dup2 fd Unix.stdin)) body;
  execute ~changes [ "call"; name ]

let token args =
  if has "auth" (Config.project ()) then failwith "Use an access token issued by your OIDC provider";
  let fields, pos = simple [ "--scopes" ] args in
  let subject = match pos with [] -> "sam" | [ s ] -> s | _ -> failwith "Expected one subject" in
  let scopes =
    match List.assoc_opt "--scopes" fields with
    | Some s -> s
    | None ->
        entries ()
        |> List.concat_map (fun entry -> String.split_on_char ' ' (lookup "scope" entry))
        |> List.sort_uniq compare |> String.concat " "
  in
  print_endline (Config.token subject scopes)

let port args =
  let flags, pos = simple [ "--port" ] args in
  no_extra pos;
  let s = Option.value (List.assoc_opt "--port" flags) ~default:"8787" in
  match int_of_string_opt s with
  | Some n when n > 0 && n < 65535 -> string_of_int n
  | _ -> failwith "Invalid port"

let invoke name args =
  let flags, body = operation name args in
  call name flags (Some body)

let main = function
  | [ "--help" ] | [ "-h" ] -> listing false
  | [] ->
      listing false;
      exit 2
  | [ "run"; ("--help" | "-h") ] -> listing true
  | "run" :: name :: args -> invoke name args
  | cmd :: args when List.mem cmd commands && help args -> usage cmd
  | [ "build" ] -> Build.build false
  | [ "bundle"; "--node"; file; name ] -> Desktop.standalone file name
  | [ "build"; "--offline" ] -> Build.build true
  | [ "lock" ] ->
      let config = Config.project () in
      if not (has "postgrest" config) then failwith "Expected PostgREST settings";
      ignore (Config.identity config);
      ignore (Mount.generate ~offline:false ~update:true config)
  | [ "key" ] -> ignore (Config.key ())
  | "token" :: args -> token args
  | "serve" :: args -> execute [ "serve"; port args ]
  | "dev" :: args -> Development.watch (port args)
  | [ "diff"; path ] ->
      (match json path with `Assoc _ -> Proto_lock.diff path | _ -> Development.diff path)
  | [ "worker" ] -> execute [ "worker"; "loop" ]
  | [ "worker"; "--once" ] -> execute [ "worker"; "once" ]
  | [ "check" ] -> Verify.run ()
  | ([ "status"; _ ] | [ "agent" ]) as args ->
      ignore (Config.bearer ());
      execute args
  | [ ("approve" | "reject"); _ ] as args -> execute args
  | "call" :: args -> (
      let flags, pos = simple [ "--key"; "--at" ] args in
      match pos with [ name ] -> call name flags None | _ -> failwith "Expected one function name")
  | cmd :: _ when List.mem cmd commands ->
      usage cmd;
      exit 2
  | name :: args -> invoke name args

let () =
  ignore (Unix.umask 0o077);
  let error msg =
    prerr_endline ("uf: " ^ msg);
    exit 1
  in
  try main (List.tl (Array.to_list Sys.argv)) with
  | Sys.Break -> ()
  | Failure msg | Invalid_argument msg | Sys_error msg | Yojson.Json_error msg | Type_error (msg, _)
    ->
      error msg
  | Unix.Unix_error (e, fn, path) ->
      error (Printf.sprintf "%s %s: %s" fn path (Unix.error_message e))
  | exn -> error (Printexc.to_string exn)
