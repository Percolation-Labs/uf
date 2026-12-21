open Lwt.Syntax

type context = { trace : string; span : string; sampled : bool }
type active = { context : context; mutable attributes : (string * string) list }

let current : active Lwt.key = Lwt.new_key ()
let hex s = String.for_all (function '0' .. '9' | 'a' .. 'f' -> true | _ -> false) s

let parse value =
  match String.split_on_char '-' value with
  | [ "00"; trace; span; flags ]
    when String.length trace = 32
         && String.length span = 16
         && String.length flags = 2
         && hex trace && hex span && hex flags
         && trace <> String.make 32 '0'
         && span <> String.make 16 '0' ->
      Some { trace; span; sampled = int_of_string ("0x" ^ flags) land 1 = 1 }
  | _ -> None

let with_parent parent f =
  let context = Option.bind parent parse in
  Lwt.with_value current (Option.map (fun context -> { context; attributes = [] }) context) f

let propagation () =
  match Lwt.get current with
  | None -> None
  | Some { context = c; _ } ->
      Some ("00-" ^ c.trace ^ "-" ^ c.span ^ if c.sampled then "-01" else "-00")

let capture () = match propagation () with None -> `Null | Some p -> `String p
let annotate fields = Option.iter (fun a -> a.attributes <- fields @ a.attributes) (Lwt.get current)
let json_parent = function `String p -> Some p | _ -> None

let random n =
  In_channel.with_open_bin "/dev/urandom" (fun ic ->
      really_input_string ic n |> String.to_seq
      |> Seq.map (fun c -> Printf.sprintf "%02x" (Char.code c))
      |> List.of_seq |> String.concat "")

let now () = `String (Printf.sprintf "%.0f" (Unix.gettimeofday () *. 1e9))

let attr key value =
  `Assoc [ ("key", `String key); ("value", `Assoc [ ("stringValue", `String value) ]) ]

let attrs fields = `List (List.map (fun (k, v) -> attr k v) fields)

let resource () =
  `Assoc
    [
      ( "attributes",
        attrs [ ("service.name", Option.value (Sys.getenv_opt "OTEL_SERVICE_NAME") ~default:"uf") ]
      );
    ]

let scope = `Assoc [ ("name", `String "uf.runtime"); ("version", `String "0.5.0") ]

let endpoint signal =
  if Sys.getenv_opt "OTEL_SDK_DISABLED" = Some "true" then None
  else
    match Sys.getenv_opt ("OTEL_EXPORTER_OTLP_" ^ String.uppercase_ascii signal ^ "_ENDPOINT") with
    | Some url -> Some url
    | None -> (
        match Sys.getenv_opt "OTEL_EXPORTER_OTLP_ENDPOINT" with
        | Some base ->
            Some
              ( String.trim base |> fun s ->
                (if String.ends_with ~suffix:"/" s then String.sub s 0 (String.length s - 1) else s)
                ^ "/v1/" ^ signal )
        | None -> if signal = "traces" then Sys.getenv_opt "UF_OTLP_URL" else None)

(* Best effort, bounded in-flight exports. No telemetry failures escape to work. *)
let pending = ref []

let emit signal payload =
  pending := List.filter Lwt.is_sleeping !pending;
  match endpoint signal with
  | Some url when List.length !pending < 8 ->
      let job =
        Lwt.catch
          (fun () ->
            Lwt_unix.with_timeout 0.5 (fun () ->
                let headers = Cohttp.Header.of_list [ ("Content-Type", "application/json") ] in
                let body = Cohttp_lwt.Body.of_string (Yojson.Safe.to_string payload) in
                let* _, response = Cohttp_lwt_unix.Client.post ~headers ~body (Uri.of_string url) in
                Cohttp_lwt.Body.drain_body response))
          (fun _ -> Lwt.return_unit)
      in
      pending := job :: !pending
  | _ -> ()

let flush () = Lwt.join (List.map Lwt.protected !pending)

let span ?(attributes = []) ?(links = []) ?(kind = 1) name mode success f =
  let parent = Option.map (fun a -> a.context) (Lwt.get current) in
  if parent = None && endpoint "traces" = None then f ()
  else
    let context =
      {
        trace = (match parent with None -> random 16 | Some p -> p.trace);
        span = random 8;
        sampled = (match parent with None -> true | Some p -> p.sampled);
      }
    in
    let active = { context; attributes = ("uf.execution", mode) :: attributes } in
    let start = now () in
    let finish ok =
      if context.sampled then
        let links =
          List.filter_map
            (fun p ->
              Option.map
                (fun c -> `Assoc [ ("traceId", `String c.trace); ("spanId", `String c.span) ])
                (parse p))
            links
        in
        let span =
          `Assoc
            ([
               ("traceId", `String context.trace);
               ("spanId", `String context.span);
               ("name", `String ("uf." ^ name));
               ("kind", `Int kind);
               ("startTimeUnixNano", start);
               ("endTimeUnixNano", now ());
               ("attributes", attrs active.attributes);
               ("links", `List links);
               ("status", `Assoc [ ("code", `Int (if ok then 1 else 2)) ]);
             ]
            @ match parent with None -> [] | Some p -> [ ("parentSpanId", `String p.span) ])
        in
        emit "traces"
          (`Assoc
             [
               ( "resourceSpans",
                 `List
                   [
                     `Assoc
                       [
                         ("resource", resource ());
                         ( "scopeSpans",
                           `List [ `Assoc [ ("scope", scope); ("spans", `List [ span ]) ] ] );
                       ];
                   ] );
             ])
    in
    Lwt.with_value current (Some active) (fun () ->
        Lwt.try_bind f
          (fun result ->
            finish (success result);
            Lwt.return result)
          (fun error ->
            finish false;
            Lwt.fail error))

let queue_metrics stats =
  let open Yojson.Safe.Util in
  let labels =
    List.map (fun name -> ("uf." ^ name, member name stats |> to_string)) [ "queue"; "build" ]
  in
  let gauge field unit =
    `Assoc
      [
        ("name", `String ("uf.queue." ^ field));
        ("unit", `String unit);
        ( "gauge",
          `Assoc
            [
              ( "dataPoints",
                `List
                  [
                    `Assoc
                      [
                        ("attributes", attrs labels);
                        ("timeUnixNano", now ());
                        ( "asDouble",
                          match member field stats with
                          | `Int n -> `Float (float n)
                          | value -> value );
                      ];
                  ] );
            ] );
      ]
  in
  emit "metrics"
    (`Assoc
       [
         ( "resourceMetrics",
           `List
             [
               `Assoc
                 [
                   ("resource", resource ());
                   ( "scopeMetrics",
                     `List
                       [
                         `Assoc
                           [
                             ("scope", scope);
                             ( "metrics",
                               `List
                                 [
                                   gauge "runnable" "{task}";
                                   gauge "running" "{task}";
                                   gauge "cleanup" "{task}";
                                   gauge "oldest_wait_seconds" "s";
                                 ] );
                           ];
                       ] );
                 ];
             ] );
       ])
