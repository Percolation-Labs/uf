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

let identity config =
  let validate keys obj =
    List.iter
      (fun k -> if not (List.mem k keys) then fail "Unknown uf.json setting %s" k)
      (names obj)
  in
  validate [ "auth"; "postgrest"; "durable"; "mount"; "anonymous_discovery" ] config;
  ignore (anonymous_discovery config);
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
