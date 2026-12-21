open Support

let main () =
  with_project "" (fun () ->
      build ();
      let secret = cmd [ "openssl"; "rand"; "-hex"; "24" ] in
      let realm =
        json
          {|{"realm":"uf","enabled":true,"clientScopes":[{"name":"quote:read","protocol":"openid-connect","attributes":{"include.in.token.scope":"true"}}],"clients":[]}|}
      in
      let client =
        json
          {|{"clientId":"test","enabled":true,"serviceAccountsEnabled":true,"protocol":"openid-connect","protocolMappers":[{"name":"uf-audience","protocol":"openid-connect","protocolMapper":"oidc-audience-mapper","config":{"included.custom.audience":"uf-orders","access.token.claim":"true"}}],"optionalClientScopes":["quote:read"]}|}
      in
      save "uf-realm.json"
        (`Assoc
           (( "clients",
              `List [ `Assoc (("secret", `String secret) :: Yojson.Safe.Util.to_assoc client) ] )
           :: List.remove_assoc "clients" (Yojson.Safe.Util.to_assoc realm)));
      let n = port () in
      let issuer = url n ^ "/realms/uf" in
      let container =
        cmd
          [
            "docker";
            "run";
            "--rm";
            "-d";
            "-p";
            Printf.sprintf "127.0.0.1:%d:8080" n;
            "-v";
            Sys.getcwd () ^ "/uf-realm.json:/opt/keycloak/data/import/uf-realm.json:ro";
            "quay.io/keycloak/keycloak:26.4.7";
            "start-dev";
            "--import-realm";
          ]
      in
      Fun.protect
        ~finally:(fun () -> ignore (cmd [ "docker"; "rm"; "-f"; container ]))
        (fun () ->
          wait ~seconds:90. (fun () ->
              try code (http ~meth:`GET (issuer ^ "/.well-known/openid-configuration")) = 200
              with _ -> false);
          let old = token () in
          save "uf.json"
            (`Assoc
               [
                 ("auth", `Assoc [ ("issuer", `String issuer); ("audience", `String "uf-orders") ]);
               ]);
          build ();
          let access scope =
            let body =
              Uri.encoded_of_query
                ([
                   ("client_id", [ "test" ]);
                   ("client_secret", [ secret ]);
                   ("grant_type", [ "client_credentials" ]);
                 ]
                @ if scope = "" then [] else [ ("scope", [ scope ]) ])
            in
            let c, _, raw =
              run
                (request
                   ~headers:[ ("content-type", "application/x-www-form-urlencoded") ]
                   ~body
                   (issuer ^ "/protocol/openid-connect/token"))
            in
            assert (c = 200);
            string (json raw) "access_token"
          in
          let jwt = access "quote:read" and body = json {|{"total":100,"people":3}|} in
          env "UF_TOKEN" jwt;
          eq (local ~body "split" []) (json {|{"each":33,"remainder":1}|});
          with_server (fun base _ _ ->
              eq (result (post base "split" body)) (json {|{"each":33,"remainder":1}|});
              assert (not (Visibility.denied (tool base "split" body)));
              List.iter
                (fun (jwt, expected) ->
                  assert (code (http ~headers:(auth jwt) ~body (base ^ "/split")) = expected))
                [
                  (old, 401);
                  (access "", 403);
                  (String.sub jwt 0 (String.length jwt - 6) ^ "badbad", 401);
                ])))
