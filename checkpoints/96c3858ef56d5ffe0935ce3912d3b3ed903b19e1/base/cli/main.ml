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
  | "preview" :: args ->
      let flags, pos = simple ["--input"] args in
      let name = match pos with [name] -> name | _ ->
        failwith "Usage: uf preview NAME [--input JSON] (or read JSON from stdin)" in
      Option.iter (fun data -> with_input data (fun fd -> Unix.dup2 fd Unix.stdin))
        (List.assoc_opt "--input" flags);
      execute ["preview"; name]
  | [ "topics" ] -> execute [ "topics" ]
  | [ "subscriptions" ] -> execute [ "subscriptions" ]
  | [ "subscriptions"; "retire"; name ] -> execute [ "subscriptions"; "retire"; name ]
  | [ "subscriptions"; "activate"; "--subject"; subject ] ->
      execute [ "subscriptions"; "activate"; subject ]
  | [ ("retry" | "skip") as action; id ] -> execute [action; id]
  | "submit" :: args ->
      let flags, pos = simple ["--topic"; "--idempotency-key"; "--input"] args in
      no_extra pos;
      let topic = match List.assoc_opt "--topic" flags with
        | Some t -> t | None -> failwith "Expected --topic" in
      let entry = match List.find_opt (fun e ->
        has "topic" e && member "name" (member "topic" e) = `String topic) (entries ()) with
        | Some e -> e | None -> failwith "Unknown topic" in
      let key = match List.assoc_opt "--idempotency-key" flags with
        | Some k -> k | None -> failwith "Expected --idempotency-key" in
      call (lookup "name" entry) ["--key",key] (List.assoc_opt "--input" flags)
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
  | "serve" :: args ->
      let flags, pos = simple [ "--port"; "--consumers"; "--queue" ] args in
      no_extra pos;
      let count = Option.value (List.assoc_opt "--consumers" flags) ~default:"0" in
      (match int_of_string_opt count with
      | Some n when n >= 0 && n <= 32 -> ()
      | _ -> failwith "Consumer count must be 0..32");
      let p = Option.value (List.assoc_opt "--port" flags) ~default:"8787" in
      execute ~changes:["UF_QUEUE", Some (Option.value (List.assoc_opt "--queue" flags) ~default:"default")] [ "serve"; port [ "--port"; p ]; count ]
  | "dev" :: args -> Development.watch (port args)
  | [ "diff"; path ] ->
      (match json path with
       | `Assoc fields when List.mem_assoc "topics" fields -> Development.diff_events path
       | `Assoc _ -> Proto_lock.diff path | _ -> Development.diff path)
  | (("worker" | "observe") as command) :: args ->
      let once = List.mem "--once" args in
      let flags, pos = simple ["--queue"] (List.filter ((<>) "--once") args) in
      no_extra pos;
      execute ~changes:["UF_QUEUE", Some (Option.value (List.assoc_opt "--queue" flags) ~default:"default")]
        [command; if once then "once" else "loop"]
  | "queue-stats" :: args ->
      let flags, pos = simple ["--queue"] args in no_extra pos;
      execute ~changes:["UF_QUEUE", Some (Option.value (List.assoc_opt "--queue" flags) ~default:"default")]
        ["queue-stats"]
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
