open Lwt.Syntax
open Yojson.Safe.Util

type actor = { subject : string; scopes : string list; expires : int }

let context : actor Lwt.key = Lwt.new_key ()
let current () = Lwt.get context
let subject () = Option.map (fun a -> a.subject) (current ())
let with_actor actor work = Lwt.with_value context (Some actor) work

let claims ~issuer ~audience ~scope_claim now payload =
  let field k = member k payload |> to_string in
  let subject = field "sub" and expires = member "exp" payload |> to_int in
  let fields = to_assoc payload |> List.map fst in
  let time = Ptime.to_float_s now in
  let active =
    match List.assoc_opt "nbf" (to_assoc payload) with
    | None -> true
    | Some (`Int n) -> float_of_int n <= time
    | _ -> false
  in
  let audiences =
    match member "aud" payload with
    | `List xs -> List.map to_string xs
    | `String s -> [ s ]
    | _ -> []
  in
  let scopes =
    match member scope_claim payload with
    | `String s -> String.split_on_char ' ' s
    | `List xs -> List.map to_string xs
    | _ -> []
  in
  if
    List.length fields <> List.length (List.sort_uniq String.compare fields)
    || field "iss" <> issuer
    || (not (List.mem audience audiences))
    || String.trim subject = ""
    || (not active)
    || float_of_int expires <= time
  then None
  else Some { subject; scopes; expires }

let verify token =
  Lwt.catch
    (fun () ->
      if String.length token > 16384 || List.length (String.split_on_char '.' token) <> 3 then
        Lwt.return_none
      else
        match Oidc.configured with
        | Some config ->
            let+ now, payload = Oidc.verify config token in
            claims ~issuer:config.issuer ~audience:config.audience ~scope_claim:config.scope_claim
              now payload
        | None -> (
            let secret = Sys.getenv "UF_SECRET" in
            if String.length secret < 32 then failwith "Invalid key";
            let jwk = Jose.Jwk.make_oct secret and now = Ptime_clock.now () in
            match Jose.Jwt.of_string ~jwk ~now token with
            | Ok t when t.header.alg = `HS256 && member "role" t.payload = `String "member_user" ->
                Lwt.return
                  (claims ~issuer:"uf-local" ~audience:"uf" ~scope_claim:"scope" now t.payload)
            | _ -> Lwt.return_none))
    (fun _ -> Lwt.return_none)
