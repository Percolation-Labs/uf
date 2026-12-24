open Common

let key () =
  if not (Sys.file_exists ".env") then (
    let secret =
      In_channel.with_open_bin "/dev/urandom" (fun ic ->
          String.init 32 (fun _ -> input_char ic)
          |> String.to_seq
          |> Seq.map (fun c -> Printf.sprintf "%02x" (Char.code c))
          |> List.of_seq |> String.concat "")
    in
    let oc = open_out_gen [ Open_wronly; Open_creat; Open_excl ] 0o600 ".env" in
    output_string oc ("UF_SECRET=" ^ secret ^ "\n");
    close_out oc);
  match
    read ".env" |> String.split_on_char '\n' |> List.find_opt (matches "UF_SECRET=[a-f0-9]+")
  with
  | Some line when String.length line = 74 -> String.sub line 10 64
  | _ -> failwith "Expected UF_SECRET with 64 hex digits in .env"

let project () = if Sys.file_exists "uf.json" then json "uf.json" else `Assoc []

let anonymous_discovery config =
  match member "anonymous_discovery" config with
  | `Null -> []
  | `List values ->
      let protocols = List.map (function
        | `String ("http" | "mcp" | "grpc" as name) -> name
        | _ -> failwith "anonymous_discovery expects http, mcp or grpc") values in
      List.sort_uniq compare protocols
  | _ -> failwith "anonymous_discovery expects an array of protocol names"

type recollect_config =
  | Local of { namespace : string }
  | Remote of { url : string; namespace : string }

let nonempty_text s =
  String.trim s <> "" && not (String.exists (fun c -> Char.code c < 32 || Char.code c = 127) s)

let is_loopback_host = function
  | Some ("127.0.0.1" | "localhost" | "::1") -> true
  | _ -> false

let valid_recollect_url url =
  let uri = Uri.of_string url in
  let scheme = Uri.scheme uri and host = Uri.host uri in
  nonempty_text url
  && Option.fold ~none:false ~some:nonempty_text host
  && Uri.userinfo uri = None
  && Uri.query uri = []
  && Uri.fragment uri = None
  && (not (String.exists (function '?' | '#' | '\\' -> true | _ -> false) url))
  && Option.fold ~none:true ~some:(fun p -> p >= 1 && p <= 65535) (Uri.port uri)
  && (scheme = Some "https" || (scheme = Some "http" && is_loopback_host host))

let recollect config =
  let validate keys obj =
    List.iter
      (fun k -> if not (List.mem k keys) then fail "Unknown recollect setting %s" k)
      (names obj)
  in
  match member "recollect" config with
  | `Null -> None
  | `String "local" -> Some (Local { namespace = "local" })
  | `String s -> fail "Invalid recollect setting %S (expected \"local\" or object)" s
  | `Assoc fields as obj ->
      if List.mem_assoc "token" fields then
        failwith
          "Do not store recollect tokens in uf.json; set UF_RECOLLECT_TOKEN in the environment";
      if has "mode" obj && lookup "mode" obj = "local" then (
        validate [ "mode"; "namespace" ] obj;
        let namespace = if has "namespace" obj then lookup "namespace" obj else "local" in
        if not (nonempty_text namespace) then
          failwith "recollect namespace must be nonempty text";
        Some (Local { namespace }))
      else if has "url" obj then (
        if has "mode" obj && lookup "mode" obj <> "remote" then
          failwith "recollect mode must be \"local\" or \"remote\"";
        validate [ "url"; "namespace"; "mode" ] obj;
        let url = lookup "url" obj in
        if not (valid_recollect_url url) then
          failwith
            "recollect url must be an HTTPS or loopback HTTP URL without credentials, query or \
             fragment";
        if not (has "namespace" obj) then
          failwith "recollect requires a nonempty namespace";
        let namespace = lookup "namespace" obj in
        if not (nonempty_text namespace) then
          failwith "recollect namespace must be nonempty text";
        Some (Remote { url; namespace }))
      else failwith "recollect expects \"local\", {\"mode\":\"local\",...}, or {\"url\":...,\"namespace\":...}"
  | _ -> failwith "recollect expects \"local\" or an object"

let libraries config =
  match member "libraries" config with
  | `Null -> []
  | `List values ->
      List.map
        (function
          | `String s when matches "[A-Za-z][A-Za-z0-9_.-]*" s -> s
          | _ -> failwith "libraries expects an array of valid Dune library names")
        values
      |> List.sort_uniq compare
  | _ -> failwith "libraries expects an array of library names"

let local_libraries config =
  match member "local_libraries" config with
  | `Null -> []
  | `List values ->
      List.map
        (function
          | `String s when nonempty_text s -> s
          | _ -> failwith "local_libraries expects an array of directory paths")
        values
  | _ -> failwith "local_libraries expects an array of directory paths"

let identity config =
  let validate keys obj =
    List.iter
      (fun k -> if not (List.mem k keys) then fail "Unknown uf.json setting %s" k)
      (names obj)
  in
  validate
    [
      "auth";
      "postgrest";
      "durable";
      "mount";
      "anonymous_discovery";
      "recollect";
      "libraries";
      "local_libraries";
    ]
    config;
  ignore (anonymous_discovery config);
  ignore (recollect config);
  ignore (libraries config);
  ignore (local_libraries config);
  if not (has "auth" config) then "None"
  else
    let auth = member "auth" config in
    validate [ "issuer"; "audience"; "scope_claim" ] auth;
    let issuer = lookup "issuer" auth and audience = lookup "audience" auth in
    let scope = if has "scope_claim" auth then lookup "scope_claim" auth else "scope" in
    let uri = Uri.of_string issuer in
    if
      (not (List.for_all (matches "[!-~]+") [ issuer; audience; scope ]))
      || Uri.host uri = None
      || Uri.host uri = Some ""
      || Uri.userinfo uri <> None
      || String.exists (function '?' | '#' | '\\' -> true | _ -> false) issuer
      || String.ends_with ~suffix:"/" issuer
      || not
           (Uri.scheme uri = Some "https"
           || (Uri.scheme uri = Some "http" && Uri.host uri = Some "127.0.0.1"))
    then failwith "Expected HTTPS issuer without trailing slash or a loopback development URL";
    if member "durable" config = `Bool true then
      failwith "The demo durable queue requires local authentication";
    Printf.sprintf "Some (%S,%S,%S)" issuer audience scope

let token subject scopes =
  if has "auth" (project ()) then failwith "Use an access token issued by your OIDC provider";
  let jwk = Jose.Jwk.make_oct (key ()) in
  let header = { (Jose.Header.make_header ~typ:"JWT" jwk) with kid = None } in
  let payload =
    `Assoc
      [
        ("iss", `String "uf-local");
        ("aud", `String "uf");
        ("sub", `String subject);
        ("scope", `String scopes);
        ("role", `String "member_user");
        ("exp", `Int (int_of_float (Unix.time ()) + 3600));
      ]
  in
  match Jose.Jwt.sign ~header ~payload jwk with
  | Ok jwt -> Jose.Jwt.to_string jwt
  | Error _ -> failwith "Cannot issue token"

let recollect_token subject =
  let jwk = Jose.Jwk.make_oct (key ()) in
  let header = { (Jose.Header.make_header ~typ:"JWT" jwk) with kid = None } in
  let now = int_of_float (Unix.time ()) in
  let payload =
    `Assoc
      [
        ("iss", `String "uf-local");
        ("aud", `String "recollect");
        ("sub", `String subject);
        ("scope", `String "recollect:read recollect:write ufs:read ufs:write");
        ("iat", `Int now);
        ("nbf", `Int now);
        ("exp", `Int (now + 3600));
      ]
  in
  match Jose.Jwt.sign ~header ~payload jwk with
  | Ok jwt -> Jose.Jwt.to_string jwt
  | Error _ -> failwith "Cannot issue recollect token"

let bearer () =
  match Sys.getenv_opt "UF_TOKEN" with
  | Some t when t <> "" -> t
  | _ -> failwith "Set UF_TOKEN to a bearer JWT"

let credentials () =
  let config = project () in
  ignore (identity config);
  let previous = if Sys.file_exists ".uf/auth.json" then json ".uf/auth.json" else `Null in
  if not (Json.equal previous (member "auth" config)) then
    failwith "Authentication changed. Run uf build before serving or calling.";
  let discovery = if Sys.file_exists ".uf/discovery.json" then json ".uf/discovery.json" else `List [] in
  if discovery <> `List (List.map (fun p -> `String p) (anonymous_discovery config)) then
    failwith "Anonymous discovery changed. Run uf build before serving or calling.";
  [ ("UF_SECRET", if previous = `Null then Some (key ()) else None) ]
