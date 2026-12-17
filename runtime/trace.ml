open Lwt.Syntax

let random n =
  In_channel.with_open_bin "/dev/urandom" (fun ic ->
      let s = really_input_string ic n in
      String.to_seq s
      |> Seq.map (fun c -> Printf.sprintf "%02x" (Char.code c))
      |> List.of_seq |> String.concat "")

let now () = `String (Printf.sprintf "%.0f" (Unix.gettimeofday () *. 1e9))
let attr key v = `Assoc [ ("key", `String key); ("value", `Assoc [ ("stringValue", `String v) ]) ]

let send url start name mode ok =
  let span =
    `Assoc
      [
        ("traceId", `String (random 16));
        ("spanId", `String (random 8));
        ("name", `String ("uf." ^ name));
        ("startTimeUnixNano", start);
        ("endTimeUnixNano", now ());
        ("attributes", `List [ attr "uf.execution" mode ]);
        ("status", `Assoc [ ("code", `Int (if ok then 1 else 2)) ]);
      ]
  in
  let resource = `Assoc [ ("attributes", `List [ attr "service.name" "uf" ]) ] in
  let batch =
    `Assoc
      [
        ( "resourceSpans",
          `List
            [
              `Assoc
                [
                  ("resource", resource);
                  ("scopeSpans", `List [ `Assoc [ ("spans", `List [ span ]) ] ]);
                ];
            ] );
      ]
  in
  let body = Cohttp_lwt.Body.of_string (Yojson.Safe.to_string batch) in
  let headers = Cohttp.Header.of_list [ ("Content-Type", "application/json") ] in
  let* _, body = Cohttp_lwt_unix.Client.post ~headers ~body (Uri.of_string url) in
  Cohttp_lwt.Body.drain_body body

let span name mode success f =
  match Sys.getenv_opt "UF_OTLP_URL" with
  | None -> f ()
  | Some url ->
      let start = now () in
      let finish ok =
        Lwt.catch
          (fun () -> Lwt_unix.with_timeout 1. (fun () -> send url start name mode ok))
          (fun _ -> Lwt.return_unit)
      in
      Lwt.try_bind f
        (fun result ->
          let+ () = finish (success result) in
          result)
        (fun e ->
          let* () = finish false in
          Lwt.fail e)
