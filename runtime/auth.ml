open Yojson.Safe.Util

type actor = { subject : string; scopes : string list; expires : int }

let claims issuer audience now payload =
  let field k = member k payload |> to_string in
  let subject = field "sub" in
  let fields = to_assoc payload |> List.map fst in
  let active =
    match List.assoc_opt "nbf" (to_assoc payload) with
    | None -> true
    | Some (`Int n) -> float_of_int n <= Ptime.to_float_s now
    | _ -> false
  in
  if
    List.length fields <> List.length (List.sort_uniq String.compare fields)
    || field "iss" <> issuer
    || field "aud" <> audience
    || subject = "" || (not active)
    || to_int (member "exp" payload) <= int_of_float (Ptime.to_float_s now)
  then None
  else if field "role" <> "member_user" then None
  else
    Some
      {
        subject;
        scopes = String.split_on_char ' ' (field "scope");
        expires = to_int (member "exp" payload);
      }

let jwt ~secret ~issuer ~audience =
  if String.length secret < 32 || issuer = "" || audience = "" then
    invalid_arg "Invalid JWT configuration";
  let jwk = Jose.Jwk.make_oct secret in
  fun token ->
    try
      let now = Ptime_clock.now () in
      match String.split_on_char '.' token with
      | [ _; _; _ ] when String.length token <= 8192 -> (
          match Jose.Jwt.of_string ~jwk ~now token with
          | Ok t when t.header.alg = `HS256 -> claims issuer audience now t.payload
          | _ -> None)
      | _ -> None
    with _ -> None
