open Lwt.Syntax
open Yojson.Safe.Util

type config = { issuer : string; audience : string; scope_claim : string }

let configured =
  Option.map (fun (issuer, audience, scope_claim) -> { issuer; audience; scope_claim }) Page.oidc

let get uri =
  Lwt_unix.with_timeout 5. (fun () ->
      let* response, body = Cohttp_lwt_unix.Client.get uri in
      if Cohttp.Response.status response <> `OK then failwith "OIDC unavailable";
      let chunks = Cohttp_lwt.Body.to_stream body and buf = Buffer.create 4096 in
      let+ () =
        Lwt_stream.iter
          (fun chunk ->
            if Buffer.length buf + String.length chunk > 1048576 then failwith "Oversize metadata";
            Buffer.add_string buf chunk)
          chunks
      in
      Yojson.Safe.from_string (Buffer.contents buf))

let keys config =
  let base = Uri.of_string config.issuer in
  let* meta = get (Uri.of_string (config.issuer ^ "/.well-known/openid-configuration")) in
  let uri = Uri.of_string (member "jwks_uri" meta |> to_string) in
  if
    member "issuer" meta <> `String config.issuer
    || Uri.scheme uri <> Uri.scheme base
    || Uri.host uri <> Uri.host base
    || Uri.port uri <> Uri.port base
    || Uri.userinfo uri <> None
    || Uri.fragment uri <> None
  then failwith "Untrusted OIDC metadata";
  let+ doc = get uri in
  let usable key =
    let permits field value =
      (not (List.mem_assoc field (to_assoc key))) || member field key = `String value
    in
    member "kty" key = `String "RSA"
    && permits "use" "sig" && permits "alg" "RS256"
    && ((not (List.mem_assoc "key_ops" (to_assoc key)))
       || List.mem (`String "verify") (member "key_ops" key |> to_list))
  in
  member "keys" doc |> to_list |> List.filter usable

let cache = ref []
let fetched = ref neg_infinity
let attempted = ref neg_infinity
let lock = Lwt_mutex.create ()

let select config kid =
  let lookup () = List.filter (fun k -> member "kid" k = `String kid) !cache in
  Lwt_mutex.with_lock lock (fun () ->
      let now = Unix.gettimeofday () in
      let expired = now -. !fetched >= 300. in
      let* () =
        if (expired || lookup () = []) && now -. !attempted >= 2. then (
          attempted := now;
          let+ updated = keys config in
          cache := updated;
          fetched := Unix.gettimeofday ())
        else Lwt.return_unit
      in
      if Unix.gettimeofday () -. !fetched >= 300. then failwith "Expired key set";
      match lookup () with
      | [ key ] ->
          let fields = List.remove_assoc "alg" (to_assoc key) in
          let jwk =
            Jose.Jwk.of_pub_json (`Assoc (("alg", `String "RS256") :: fields)) |> Result.get_ok
          in
          Lwt.return jwk
      | _ -> failwith "Unknown key")

let verify config token =
  let jwt = Jose.Jwt.unsafe_of_string token |> Result.get_ok in
  let header = jwt.header in
  let kid = Option.get header.kid in
  if header.alg <> `RS256 || kid = "" || header.jwk <> None || List.mem_assoc "crit" header.extra
  then failwith "Bad JWT header";
  let* jwk = select config kid in
  let now = Ptime_clock.now () in
  let verified = Jose.Jwt.of_string ~jwk ~now token |> Result.get_ok in
  let payload = verified.payload in
  if
    not
      (List.mem header.typ [ Some "at+jwt"; Some "application/at+jwt" ]
      || (List.mem header.typ [ None; Some "JWT" ] && member "typ" payload = `String "Bearer"))
  then failwith "Expected access token";
  Lwt.return (now, payload)
