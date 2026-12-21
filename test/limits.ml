open Support
open Lwt.Syntax

let raw base name body = request ~headers:(bearer ()) ~body (base ^ "/" ^ name)
let payload n = Printf.sprintf {|{"units":%d,"price":3}|} n

let malformed base =
  List.iter
    (fun body ->
      let c, _, _ = run (raw base "quote" body) in
      assert (c = 400))
    [
      "{";
      {|{"units":1,"units":2,"price":3}|};
      {|{"data":{"x":1,"x":1}}|};
      {|{"units":NaN}|};
      "{\"x\":" ^ String.make 65 '[' ^ "0" ^ String.make 65 ']' ^ "}";
      "{\"bad\":\"\255\"}";
    ];
  let valid = payload 2 in
  let exact = valid ^ String.make ((1024 * 1024) - String.length valid) ' ' in
  let c, _, _ = run (raw base "quote" exact) in
  assert (c = 200);
  let c, _, _ = run (raw base "quote" (exact ^ " ")) in
  assert (c = 413);
  let c, _, _ =
    run (request ~chunked:true ~headers:(bearer ()) ~body:(exact ^ " ") (base ^ "/quote"))
  in
  assert (c = 413);
  let c, _, _ = run (raw base "mcp" (exact ^ " ")) in
  assert (c = 413);
  assert (code (post base "large" (json {|{"units":4194304,"price":3}|})) = 500);
  let c, _, body = run (raw base "hold" {|{"units":2,"price":-1}|}) in
  assert (c = 500 && not (contains body "private"));
  (try
     let _, _, body = run (raw base "broken" (payload 2)) in
     assert (not (contains body "private"))
   with End_of_file | Unix.Unix_error _ -> ());
  assert (code (post base "quote" order) = 200)

let slots base =
  let jobs = List.init 4 (fun i -> raw base "hold" (payload (i + 1))) in
  Fun.protect
    ~finally:(fun () ->
      for n = 1 to 5 do
        write ("release-" ^ string_of_int n) ""
      done)
    (fun () ->
      wait (fun () -> List.for_all Sys.file_exists [ "1"; "2"; "3"; "4" ]);
      assert (code (post base "quote" order) = 200);
      let c, _, _ = run (raw base "hold" (payload 5)) in
      assert (c = 503 && not (Sys.file_exists "5"));
      assert (field (field (tool base "hold" order) "result") "isError" = `Bool true));
  List.iter (fun (c, _, _) -> assert (c = 200)) (run (Lwt.all jobs));
  let jobs = List.init 32 (fun i -> raw base "pause" (payload (i + 1))) in
  Fun.protect
    ~finally:(fun () -> write "resume" "")
    (fun () ->
      wait (fun () ->
          List.for_all
            (fun i -> Sys.file_exists ("pause-" ^ string_of_int (i + 1)))
            (List.init 32 Fun.id));
      assert (code (post base "quote" order) = 503));
  List.iter (fun (c, _, _) -> assert (c = 200)) (run (Lwt.all jobs));
  assert (code (post base "quote" order) = 200)

let deadline base =
  Fun.protect
    ~finally:(fun () -> List.iter (fun n -> write ("release-" ^ string_of_int n) "") [ 6; 7; 8; 9 ])
    (fun () ->
      let start = Unix.gettimeofday () in
      let c, _, body = run (raw base "hold" (payload 6)) in
      assert (c = 503 && contains body "deadline");
      assert (Unix.gettimeofday () -. start >= 29. && Unix.gettimeofday () -. start < 38.);
      let jobs = List.init 3 (fun i -> raw base "hold" (payload (i + 7))) in
      wait (fun () -> List.for_all Sys.file_exists [ "7"; "8"; "9" ]);
      let c, _, _ = run (raw base "hold" (payload 2)) in
      assert (c = 503);
      List.iter (fun n -> write ("release-" ^ string_of_int n) "") [ 7; 8; 9 ];
      List.iter (fun (c, _, _) -> assert (c = 200)) (run (Lwt.all jobs)))

let http_limits () =
  with_project "platform" (fun () ->
      write "functions.ml" (read "functions.ml" ^ fixture "hardening");
      mock
        (fun req _ ->
          match Uri.path (Cohttp.Request.uri req) with
          | "/rpc/uf_access" ->
              reply
                (`Assoc
                   (List.map
                      (fun n -> (n, `String "quote:read"))
                      [ "quote"; "hold"; "large"; "installments"; "pause"; "broken" ]))
          | _ -> reply ~code:404 (`Assoc []))
        (fun backend ->
          edit "uf.json" "http://127.0.0.1:3392" backend;
          build ();
          login ();
          with_server (fun base _ _ ->
              malformed base;
              slots base;
              deadline base)))

let worker () =
  with_project "platform" (fun () ->
      let claims = ref (-1) and finished = ref [] and finishing = ref false in
      let release, wake = Lwt.wait () in
      mock
        (fun req raw ->
          let path = Uri.path (Cohttp.Request.uri req) in
          if path = "/rpc/uf_claim" then (
            incr claims;
            if !claims = 0 then Lwt.fail End_of_file
            else if !claims = 1 then reply ~code:503 (`Assoc [])
            else if !claims <= 3 then
              reply
                (`Assoc
                   [
                     ("operation", `String "estimate");
                     ("attempt", `Int 1);
                     ("context", `Assoc []);
                     ("lease", `String "lease");
                     ("step", `Int 0);
                     ("run_id", `String (string_of_int !claims));
                     ("input", order);
                   ])
            else reply ~code:403 (`Assoc []))
          else if path = "/rpc/uf_finish" then (
            let body = json raw in
            finished := body :: !finished;
            if string body "ref" = "2" then reply ~code:409 (`Assoc [])
            else (
              finishing := true;
              let* () = release in
              reply (`Assoc [])))
          else reply ~code:404 (`Assoc []))
        (fun backend ->
          edit "uf.json" "http://127.0.0.1:3392" backend;
          build ();
          let p = spawn [ uf; "worker" ] in
          wait (fun () -> !finishing);
          p#kill Sys.sigterm;
          sleep 0.15;
          assert (alive p);
          Lwt.wakeup_later wake ();
          assert (run p#status = Unix.WEXITED 0);
          assert (List.rev_map (fun j -> string j "ref") !finished = [ "2"; "3" ] && !claims = 3);
          eq (field (List.hd !finished) "value") (json {|{"amount":12}|});
          ignore (cli ~deny:true [ "worker" ]);
          assert (!claims = 4)))

let grpc () =
  with_project "" (fun () ->
      write "functions.ml" (fixture "grpc_limits");
      build ();
      login ();
      with_server (fun _ port _ ->
          let port = port + 1 and headers = bearer () in
          let call name id data =
            let bytes =
              Wire.protobuf "encode"
                ("uf.v1." ^ name ^ "Request")
                (Printf.sprintf "submit {input {id:%d data:%S}}" id data)
            in
            Wire.raw ~headers port name bytes
          in
          let rejected promise =
            match run promise with
            | Ok (_, s) ->
                if Grpc.Status.code s <> Grpc.Status.Resource_exhausted then
                  failwith (Grpc.Status.show s)
            | Error _ -> failwith "missing gRPC status"
          in
          rejected (call "Small" 0 (String.make 200 'x'));
          rejected (call "Large" 0 (String.make (1024 * 1024) 'x'));
          rejected (call "Large" (4 * 1024 * 1024) "");
          let first = call "Limited" 1 "" in
          wait (fun () -> Sys.file_exists "1");
          rejected (call "Limited" 2 "");
          assert (not (Sys.file_exists "2"));
          write "release" "";
          (match run first with
          | Ok (_, s) -> assert (Grpc.Status.code s = Grpc.Status.OK)
          | _ -> assert false);
          Sys.remove "release";
          let jobs = List.init 32 (fun n -> call "Pause" (n + 100) "") in
          wait (fun () ->
              List.for_all
                (fun n -> Sys.file_exists (string_of_int (n + 100)))
                (List.init 32 Fun.id));
          rejected (call "Pause" 132 "");
          assert (not (Sys.file_exists "132"));
          write "release" "";
          List.iter
            (function
              | Ok (_, s) -> assert (Grpc.Status.code s = Grpc.Status.OK) | _ -> assert false)
            (run (Lwt.all jobs));
          ignore (Wire.call ~headers port "Small" "submit {input {id:0 data:\"recovered\"}}")))

let main () =
  worker ();
  http_limits ()
