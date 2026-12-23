open Lwt.Syntax

type webhook_record = { event_type : string; source : string; summary : string }
[@@deriving yojson]

type delivery_record = { target_url : string; status_code : int; signature : string }
[@@deriving yojson]

let inbound_log =
  Recollect.Log.define ~name:"webhook_events" ~version:1 ~encode:webhook_record_to_yojson
    ~decode:webhook_record_of_yojson ()

let outbound_log =
  Recollect.Log.define ~name:"webhook_deliveries" ~version:1 ~encode:delivery_record_to_yojson
    ~decode:delivery_record_of_yojson ()

type inbound_event = { event_id : string; event_type : string; source : string; summary : string }
type inbound_ack = { event_id : string; status : string; received_by : string }

let%universal receive_webhook : inbound_event -> (inbound_ack, string) result Lwt.t =
 fun q ->
  let actor = Option.value (Auth.subject ()) ~default:"local" in
  let+ res =
    Recollect.Log.append inbound_log ~key:q.event_id ~expected_rev:0L
      { event_type = q.event_type; source = q.source; summary = q.summary }
  in
  match res with
  | Ok _ -> Ok { event_id = q.event_id; status = "accepted"; received_by = actor }
  | Error (Recollect.Log.Conflict _) ->
      Ok { event_id = q.event_id; status = "duplicate"; received_by = actor }
  | Error (Recollect.Log.Failed msg) -> Error msg
[@@description "Receive an HMAC-SHA256 signed inbound webhook and deduplicate via Recollect CAS."]
[@@scope "webhooks:receive"]
[@@webhook ("X-Hub-Signature-256", "WEBHOOK_SECRET")]

type outbound_input = { target_url : string; event_id : string; payload : string }
type outbound_receipt = { event_id : string; status_code : int; signature : string }

let%universal send_webhook : outbound_input -> (outbound_receipt, string) result Lwt.t =
 fun q ->
  let uri = Uri.of_string q.target_url in
  let allowed =
    match (Uri.scheme uri, Uri.host uri) with
    | Some "https", Some h when String.trim h <> "" -> true
    | Some "http", Some ("127.0.0.1" | "localhost") -> true
    | _ -> false
  in
  if not allowed then Lwt.return (Error "target_url must be HTTPS or loopback HTTP")
  else
    match Sys.getenv_opt "OUTBOUND_WEBHOOK_SECRET" with
    | None -> Lwt.return (Error "OUTBOUND_WEBHOOK_SECRET is not set")
    | Some secret when String.trim secret = "" ->
        Lwt.return (Error "OUTBOUND_WEBHOOK_SECRET is empty")
    | Some secret ->
        let sig_hex = "sha256=" ^ Digestif.SHA256.(hmac_string ~key:secret q.payload |> to_hex) in
        let headers =
          Cohttp.Header.of_list
            [
              ("Content-Type", "application/json");
              ("X-Hub-Signature-256", sig_hex);
              ("X-Webhook-Id", q.event_id);
            ]
        in
        let* resp, body =
          Cohttp_lwt_unix.Client.post ~headers ~body:(Cohttp_lwt.Body.of_string q.payload) uri
        in
        let* () = Cohttp_lwt.Body.drain_body body in
        let status_code = Cohttp.Response.status resp |> Cohttp.Code.code_of_status in
        let+ logged =
          Recollect.Log.append outbound_log ~key:q.event_id
            { target_url = q.target_url; status_code; signature = sig_hex }
        in
        (match logged with
        | Ok _ -> Ok { event_id = q.event_id; status_code; signature = sig_hex }
        | Error (Recollect.Log.Conflict m | Recollect.Log.Failed m) -> Error m)
[@@description "Sign and deliver an outbound webhook with HMAC-SHA256 and record its receipt."]
[@@scope "webhooks:send"]

type list_input = { limit : int option }
type list_output = { event_ids : string list }

let%universal list_webhook_events : list_input -> (list_output, string) result Lwt.t =
 fun q ->
  let+ res = Recollect.Log.keys ?limit:q.limit inbound_log in
  Result.map (fun event_ids -> { event_ids }) res
[@@description "List received inbound webhook event IDs stored in Recollect."]
[@@scope "webhooks:read"]
