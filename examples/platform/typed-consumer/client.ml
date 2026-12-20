type uf_http_response = { status : int; body : Yojson.Safe.t; location : string option }
type quote_input = { price : int; units : int } [@@deriving yojson]
type quote_output = { amount : int } [@@deriving yojson]
let quote ~post q = let open Lwt.Syntax in let+ raw = post "/quote" (quote_input_to_yojson q) in quote_output_of_yojson raw
type installments_input = { price : int; units : int } [@@deriving yojson]
type installments_output = { amount : int; number : int } [@@deriving yojson]
let installments ~stream q = stream "/installments" (installments_input_to_yojson q) installments_output_of_yojson
type estimate_input = { price : int; units : int } [@@deriving yojson]
type estimate_output = { amount : int } [@@deriving yojson]
type estimate_error = Invalid_order of string [@@deriving yojson]
let estimate_decode status raw =
  match status,raw with
  | 200,value -> Result.map_error (fun msg -> `Decode msg) (estimate_output_of_yojson value)
  | 422,`Assoc [("error",`Assoc fields)] ->
      let args = match List.assoc_opt "details" fields with Some x -> [x] | None -> [] in
      (match List.assoc_opt "code" fields with
       | Some code -> (match estimate_error_of_yojson (`List (code :: args)) with
         | Ok err -> Error (`Domain err) | Error msg -> Error (`Decode msg))
       | None -> Error (`Decode "Missing error code"))
  | code,_ -> Error (`Http (code,raw))
type estimate_run = { run_id : string }
type estimate_invocation = Estimate_submit of { input : estimate_input; key : string; at : int option } | Estimate_resume of estimate_run
type estimate_outcome = Estimate_pending of estimate_run * string | Estimate_completed of estimate_output | Estimate_domain_error of estimate_error | Estimate_declined | Estimate_failed of string | Estimate_transport_error of int * Yojson.Safe.t
let estimate_decode_domain_error body = match Yojson.Safe.Util.member "error" body with
| `Assoc fields -> (match List.assoc_opt "code" fields with | Some code -> let args = match List.assoc_opt "details" fields with Some x -> [x] | None -> [] in (match estimate_error_of_yojson (`List (code :: args)) with | Ok error -> Ok error | Error message -> Error message) | None -> Error "Missing error code")
| _ -> Error "Invalid domain error"
let estimate_parse response =
  match response.status with
  | 202 ->
      (match response.location with
       | Some location ->
           (match String.index_opt location '=' with
            | Some i -> Ok (Estimate_pending ({ run_id = String.sub location (i + 1) (String.length location - i - 1) }, "queued"))
            | None -> Error "Missing run ID in Location")
       | None -> Error "Missing Location header")
  | 200 -> Result.map (fun value -> Estimate_completed value) (estimate_output_of_yojson response.body)
  | 422 -> Result.map (fun value -> Estimate_domain_error value) (estimate_decode_domain_error response.body)
  | 409 when Yojson.Safe.Util.member "code" response.body = `String "approval_declined" -> Ok Estimate_declined
  | 503 when Yojson.Safe.Util.member "code" response.body = `String "run_failed" ->
      let message = match Yojson.Safe.Util.member "error" response.body with `String s -> s | _ -> "Run failed" in
      Ok (Estimate_failed message)
  | code -> Ok (Estimate_transport_error (code, response.body))
let estimate ~submit ~resume = function
  | Estimate_submit { input; key; at } ->
      let open Lwt.Syntax in
      let+ response = submit ~key ~at ~path:"/estimate" (estimate_input_to_yojson input) in
      estimate_parse response
  | Estimate_resume run ->
      let open Lwt.Syntax in
      let+ response = resume ~path:("/estimate?run_id=" ^ run.run_id) in
      estimate_parse response
type later_input = { price : int; units : int } [@@deriving yojson]
type later_output = { amount : int } [@@deriving yojson]
type later_error = string [@@deriving yojson]
type later_run = { run_id : string }
type later_invocation = Later_submit of { input : later_input; key : string; at : int option } | Later_resume of later_run
type later_outcome = Later_pending of later_run * string | Later_completed of later_output | Later_domain_error of later_error | Later_declined | Later_failed of string | Later_transport_error of int * Yojson.Safe.t
let later_decode_domain_error body = match Yojson.Safe.Util.member "error" body with
| `String message -> Ok message | _ -> Error "Invalid domain error"
let later_parse response =
  match response.status with
  | 202 ->
      (match response.location with
       | Some location ->
           (match String.index_opt location '=' with
            | Some i -> Ok (Later_pending ({ run_id = String.sub location (i + 1) (String.length location - i - 1) }, "queued"))
            | None -> Error "Missing run ID in Location")
       | None -> Error "Missing Location header")
  | 200 -> Result.map (fun value -> Later_completed value) (later_output_of_yojson response.body)
  | 422 -> Result.map (fun value -> Later_domain_error value) (later_decode_domain_error response.body)
  | 409 when Yojson.Safe.Util.member "code" response.body = `String "approval_declined" -> Ok Later_declined
  | 503 when Yojson.Safe.Util.member "code" response.body = `String "run_failed" ->
      let message = match Yojson.Safe.Util.member "error" response.body with `String s -> s | _ -> "Run failed" in
      Ok (Later_failed message)
  | code -> Ok (Later_transport_error (code, response.body))
let later ~submit ~resume = function
  | Later_submit { input; key; at } ->
      let open Lwt.Syntax in
      let+ response = submit ~key ~at ~path:"/later" (later_input_to_yojson input) in
      later_parse response
  | Later_resume run ->
      let open Lwt.Syntax in
      let+ response = resume ~path:("/later?run_id=" ^ run.run_id) in
      later_parse response
type review_input = { price : int; units : int } [@@deriving yojson]
type review_output = { amount : int } [@@deriving yojson]
type review_error = string [@@deriving yojson]
type review_run = { run_id : string }
type review_invocation = Review_submit of { input : review_input; key : string; at : int option } | Review_resume of review_run
type review_outcome = Review_pending of review_run * string | Review_completed of review_output | Review_domain_error of review_error | Review_declined | Review_failed of string | Review_transport_error of int * Yojson.Safe.t
let review_decode_domain_error body = match Yojson.Safe.Util.member "error" body with
| `String message -> Ok message | _ -> Error "Invalid domain error"
let review_parse response =
  match response.status with
  | 202 ->
      (match response.location with
       | Some location ->
           (match String.index_opt location '=' with
            | Some i -> Ok (Review_pending ({ run_id = String.sub location (i + 1) (String.length location - i - 1) }, "queued"))
            | None -> Error "Missing run ID in Location")
       | None -> Error "Missing Location header")
  | 200 -> Result.map (fun value -> Review_completed value) (review_output_of_yojson response.body)
  | 422 -> Result.map (fun value -> Review_domain_error value) (review_decode_domain_error response.body)
  | 409 when Yojson.Safe.Util.member "code" response.body = `String "approval_declined" -> Ok Review_declined
  | 503 when Yojson.Safe.Util.member "code" response.body = `String "run_failed" ->
      let message = match Yojson.Safe.Util.member "error" response.body with `String s -> s | _ -> "Run failed" in
      Ok (Review_failed message)
  | code -> Ok (Review_transport_error (code, response.body))
let review ~submit ~resume = function
  | Review_submit { input; key; at } ->
      let open Lwt.Syntax in
      let+ response = submit ~key ~at ~path:"/review" (review_input_to_yojson input) in
      review_parse response
  | Review_resume run ->
      let open Lwt.Syntax in
      let+ response = resume ~path:("/review?run_id=" ^ run.run_id) in
      review_parse response
