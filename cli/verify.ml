open Common

let parse stream raw =
  if stream then
    `List
      (String.split_on_char '\n' raw
      |> List.filter (fun s -> s <> "")
      |> List.map (fun s -> Json.from_string s))
  else Json.from_string raw

let controls ~recollect_changes entry case =
  let mode = lookup "execution" entry in
  let key = if Client.deferred entry then Some (lookup "key" case) else None in
  let at =
    if mode = "scheduled" then Some (member "at" case |> to_int |> string_of_int) else None
  in
  let header k v = Option.map (fun s -> (k, s)) v in
  let headers = List.filter_map Fun.id [ header "Idempotency-Key" key; header "X-UF-Run-At" at ] in
  let extra =
    List.filter_map Fun.id
      [
        Option.map (fun s -> ("idempotency_key", `String s)) key;
        Option.map (fun _ -> ("run_at", member "at" case)) at;
      ]
  in
  (env ([ ("UF_KEY", key); ("UF_AT", at) ] @ recollect_changes @ Config.credentials ()), headers, extra)

let tool base token name arguments rejected =
  let params = `Assoc [ ("name", `String name); ("arguments", `Assoc arguments) ] in
  let body =
    `Assoc
      [
        ("jsonrpc", `String "2.0");
        ("id", `Int 1);
        ("method", `String "tools/call");
        ("params", params);
      ]
  in
  let result = request ~body token (base ^ "/mcp") |> Json.from_string |> member "result" in
  if member "isError" result = `Bool true <> rejected then failwith "unexpected MCP error state";
  member "structuredContent" result

let check ~recollect_changes base token entry case =
  let name = lookup "name" entry and args = member "input" case and rejected = has "error" case in
  let mcp = member "mcp" entry = `Bool true and deferred = Client.deferred entry in
  if rejected && (member "errors" entry = `List [] || has "expected" case) then
    failwith "Expected a single declared business error";
  if deferred && has "expected" case then failwith "Deferred checks compare run IDs only";
  let env, headers, extra = controls ~recollect_changes entry case in
  let local =
    with_input (Json.to_string args) (fun input ->
        capture ~input ~env ~error:rejected [ server; "call"; name ])
  in
  let remote =
    if not (supports "http" entry) then local
    else if deferred then
      let uri = Uri.of_string (base ^ "/" ^ name) in
      let headers =
        Cohttp.Header.of_list
          (("Authorization", "Bearer " ^ token) :: ("Content-Type", "application/json") :: headers)
      in
      let response, raw =
        Lwt_main.run
          (Lwt_unix.with_timeout 15. (fun () ->
               let open Lwt.Syntax in
               let* response, body =
                 Cohttp_lwt_unix.Client.post ~headers
                   ~body:(Cohttp_lwt.Body.of_string (Json.to_string args)) uri
               in
               let+ raw = Cohttp_lwt.Body.to_string body in
               (response, raw)))
      in
      let code = Cohttp.Response.status response |> Cohttp.Code.code_of_status in
      if code <> 202 || raw <> "" then failwith "deferred HTTP submit must return an empty 202";
      let location = Cohttp.Header.get (Cohttp.Response.headers response) "location" in
      (match location with
      | None -> failwith "deferred HTTP submit missing Location"
      | Some location ->
          let uri = Uri.of_string (base ^ location) in
          let run_id = Uri.get_query_param uri "run_id" in
          Json.to_string (`Assoc [ ("run_id", `String (Option.value run_id ~default:"")) ]))
    else
      request ~headers ~body:args ~status:(if rejected then 422 else 200) token (base ^ "/" ^ name)
  in
  let decode = parse (lookup "execution" entry = "stream") in
  let results =
    [ decode local; decode remote ]
    @ if mcp then [ tool base token name (to_assoc args @ extra) rejected ] else []
  in
  let outcome =
    if deferred then (
      let id = lookup "run_id" (List.hd results) in
      if not (List.for_all (fun item -> lookup "run_id" item = id) results) then
        failwith "different run IDs";
      if supports "http" entry then (
      let resume_uri = Uri.add_query_param' (Uri.of_string (base ^ "/" ^ name)) ("run_id", id) in
      let response =
        Lwt_main.run
          (Lwt_unix.with_timeout 15. (fun () ->
               Cohttp_lwt_unix.Client.get
                 ~headers:(Cohttp.Header.of_list [ ("Authorization", "Bearer " ^ token) ])
                 resume_uri))
        |> fst
      in
      let code = Cohttp.Response.status response |> Cohttp.Code.code_of_status in
      if code <> 202 then failwith "same-operation HTTP resume should remain pending");
      if mcp then (
        let resumed = tool base token name [ ("run_id", `String id) ] false in
        if member "kind" resumed <> `String "pending" || member "run_id" resumed <> `String id then
          failwith "same-tool MCP resume should remain pending");
      id)
    else
      let expected =
        if rejected then `Assoc [ ("error", member "error" case) ] else member "expected" case
      in
      if not (List.for_all (Json.equal expected) results) then
        failwith "response differs from expected result";
      "passed"
  in
  Printf.printf "%s · local%s%s · %s\n%!" name
    (if supports "http" entry then " + HTTP" else "") (if mcp then " + MCP" else "") outcome

let missing base token entry case =
  if supports "http" entry then (
  let url = base ^ "/" ^ lookup "name" entry and args = member "input" case |> to_assoc in
  List.iter
    (fun k ->
      let body = `Assoc (List.remove_assoc k args) in
      let err = request ~body ~status:422 token url |> Json.from_string in
      if member "error" err <> `String "Invalid arguments" then
        fail "Expected rejection without %s" k)
    (member "input" entry |> member "required" |> strings))

let port () =
  let with_socket f =
    let fd = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
    Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> f fd)
  in
  let rec choose remaining =
    if remaining = 0 then failwith "no available HTTP/gRPC port pair";
    let candidate = with_socket (fun http ->
        Unix.bind http (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
        match Unix.getsockname http with
        | Unix.ADDR_INET (_, p) when p < 65535 ->
            with_socket (fun grpc ->
                try
                  Unix.bind grpc (Unix.ADDR_INET (Unix.inet_addr_loopback, p + 1));
                  Some p
                with Unix.Unix_error (Unix.EADDRINUSE, _, _) -> None)
        | _ -> None)
    in
    match candidate with Some p -> string_of_int p | None -> choose (remaining - 1)
  in
  choose 100

let run () =
  Recollect_store.with_recollect (fun ~changes:recollect_changes ->
      let token = Config.bearer () and p = port () in
      let base = "http://127.0.0.1:" ^ p and catalog = entries () in
      let cases = json "checks.json" |> to_list in
      if cases = [] then failwith "empty checks.json";
      let checked = Hashtbl.create 16 in
      let null = Unix.openfile "/dev/null" [ Unix.O_WRONLY ] 0 in
      let pid =
        spawn ~env:(env (recollect_changes @ Config.credentials ())) ~out:null [ server; "serve"; p ]
      in
      Unix.close null;
      Fun.protect
        ~finally:(fun () -> try stop pid with Unix.Unix_error (Unix.ECHILD, _, _) -> ())
        (fun () ->
          let rec ready n =
            if n = 0 then failwith "test server readiness timed out";
            (match waitpid [ Unix.WNOHANG ] pid with
            | 0, _ -> ()
            | _, Unix.WEXITED code -> fail "test server exited with status %d" code
            | _ -> failwith "test server terminated before becoming ready");
            try ignore (request "" (base ^ "/docs"))
            with _ ->
              Unix.sleepf 0.03;
              ready (n - 1)
          in
          ready 100;
          List.iteri
            (fun i case ->
              let name = lookup "operation" case in
              try
                let entry = List.find (fun e -> lookup "name" e = name) catalog in
                check ~recollect_changes base token entry case;
                if not (Hashtbl.mem checked name) then (
                  missing base token entry case;
                  Hashtbl.add checked name ())
              with
              | Failure msg -> fail "check: case %d: %s" (i + 1) msg
              | Not_found -> fail "Unknown operation %s" name)
            cases))
