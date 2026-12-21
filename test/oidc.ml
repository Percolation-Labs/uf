open Support
open Yojson.Safe.Util

let main () =
  Mirage_crypto_rng_unix.use_default ();
  with_project "" (fun () ->
      let keys = ref [] and issuer = ref "" and discovery = ref None and jwks = ref None in
      mock
        (fun req _ ->
          assert (Cohttp.Header.get (Cohttp.Request.headers req) "authorization" = None);
          if Uri.path (Cohttp.Request.uri req) = "/realm/.well-known/openid-configuration" then
            reply
              (`Assoc
                 [
                   ("issuer", `String (Option.value !discovery ~default:!issuer));
                   ("jwks_uri", `String (Option.value !jwks ~default:(!issuer ^ "/keys")));
                 ])
          else reply (`Assoc [ ("keys", `List !keys) ]))
        (fun base ->
          issuer := base ^ "/realm";
          save "uf.json"
            (`Assoc
               [
                 ( "auth",
                   `Assoc
                     [
                       ("issuer", `String !issuer);
                       ("audience", `String "api");
                       ("scope_claim", `String "grants");
                     ] );
               ]);
          build ();
          assert (not (Sys.file_exists ".env"));
          let rotate kid =
            let pem =
              cmd [ "openssl"; "genpkey"; "-algorithm"; "RSA"; "-pkeyopt"; "rsa_keygen_bits:2048" ]
            in
            let key = Jose.Jwk.of_priv_pem pem |> Result.get_ok in
            let pub = Jose.Jwk.to_pub_json key |> to_assoc in
            keys :=
              [
                `Assoc
                  (("kid", `String kid) :: ("use", `String "sig") :: List.remove_assoc "kid" pub);
              ];
            fun ?(typ = "at+jwt") updates ->
              let defaults =
                [
                  ("iss", `String !issuer);
                  ("aud", `List [ `String "api"; `String "other" ]);
                  ("sub", `String "sam");
                  ("exp", `Int (int_of_float (Unix.time ()) + 120));
                  ("grants", `List [ `String "quote:read" ]);
                ]
              in
              let payload =
                `Assoc
                  (updates @ List.filter (fun (k, _) -> not (List.mem_assoc k updates)) defaults)
              in
              let header =
                Jose.Header.make_header ~typ ~alg:`RS256 ~extra:[ ("kid", `String kid) ] key
              in
              Jose.Jwt.sign ~header ~payload key |> Result.get_ok |> Jose.Jwt.to_string
          in
          let sign = rotate "first" in
          with_server (fun base _ _ ->
              let check token =
                code
                  (http ~headers:(auth token)
                     ~body:(json {|{"total":10,"people":3}|})
                     (base ^ "/split"))
              in
              assert (check (sign []) = 200);
              List.iter
                (fun update -> assert (check (sign [ update ]) = 401))
                [
                  ("aud", `String "wrong");
                  ("iss", `String (!issuer ^ "/other"));
                  ("exp", `Int 1);
                  ("nbf", `Int (int_of_float (Unix.time ()) + 90));
                  ("sub", `String "");
                ];
              assert (check (sign ~typ:"JWT" []) = 401);
              assert (check (sign [ ("grants", `List [ `String "read" ]) ]) = 403);
              assert (check (sign [ ("grants", `String "quote:read") ]) = 200);
              let next = rotate "second" in
              sleep 2.1;
              assert (check (next []) = 200 && check (sign []) = 401);
              List.iter
                (fun (target, value) ->
                  target := Some value;
                  env "UF_TOKEN" (next []);
                  has (cli ~deny:true [ "run"; "split"; "--total"; "1"; "--people"; "1" ]) "401";
                  target := None)
                [ (discovery, "https://example.invalid"); (jwks, "http://127.0.0.1:1/keys") ]);
          Sys.remove "uf.json";
          ignore (cli ~deny:true [ "serve" ])))
