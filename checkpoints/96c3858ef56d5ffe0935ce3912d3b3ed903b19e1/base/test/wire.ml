open Support
open Lwt.Syntax
open Lwt.Infix

(* Flush the complete HTTP/2 body before END_STREAM, including requests larger
   than the flow-control window. The library supplies gRPC message framing. *)
let unary bytes writer reader =
  let sent, wake = Lwt.wait () in
  H2.Body.Writer.write_string writer (Grpc.Message.make bytes);
  H2.Body.Writer.flush writer (fun () ->
      H2.Body.Writer.close writer;
      Lwt.wakeup_later wake ());
  let* () = sent in
  let* body = reader in
  let buffer = Grpc.Buffer.v () and done_, complete = Lwt.wait () in
  let rec on_read data ~off ~len =
    Grpc.Buffer.copy_from_bigstringaf ~src:data ~src_off:off ~dst:buffer ~length:len;
    H2.Body.Reader.schedule_read body ~on_read ~on_eof
  and on_eof () = Lwt.wakeup_later complete (Grpc.Message.extract buffer) in
  H2.Body.Reader.schedule_read body ~on_read ~on_eof;
  done_

let raw ?(headers = []) ?(service = "uf.v1.Functions") port rpc bytes =
  let socket = Lwt_unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  let* () = Lwt_unix.connect socket (Unix.ADDR_INET (Unix.inet_addr_loopback, port)) in
  let failure, wake = Lwt.wait () in
  let error_handler _ =
    if Lwt.is_sleeping failure then Lwt.wakeup_later_exn wake (Failure "HTTP/2 connection failed")
  in
  let* conn = H2_lwt_unix.Client.create_connection ~error_handler socket in
  Lwt.finalize
    (fun () ->
      (* A gRPC error may end in the initial headers, without a DATA frame.
       grpc-lwt 0.2 reads only trailers; preserve the trailers-only status. *)
      let initial_status = ref None in
      let do_request ?flush_headers_immediately ?trailers_handler req ~response_handler =
        H2_lwt_unix.Client.request conn ~error_handler ?flush_headers_immediately ?trailers_handler
          req ~response_handler:(fun response body ->
            if H2.Headers.get response.H2.Response.headers "grpc-status" <> None then
              initial_status := Some (Grpc.Status.extract_status response.headers);
            response_handler response body)
      in
      Lwt.pick
        [
          failure;
          Lwt_unix.with_timeout 40. (fun () ->
              Grpc_lwt.Client.call ~scheme:"http" ~service ~rpc
                ~headers:
                  (H2.Headers.of_list
                     (("te", "trailers") :: ("content-type", "application/grpc+proto") :: headers))
                ~do_request ~handler:(unary bytes) ());
        ]
      >|= function
      | Ok (body, status) -> Ok (body, Option.value !initial_status ~default:status)
      | Error e -> Error e)
    (fun () -> H2_lwt_unix.Client.shutdown conn)

let protobuf ?(file = "uf") mode message input =
  cmd ~trim:false ~input
    [ "protoc"; "-I.uf"; "--" ^ mode ^ "=" ^ message; ".uf/" ^ file ^ ".proto" ]

let call ?headers ?(service = "uf.v1.Functions") ?(file = "uf") ?(package = "uf.v1") port name input
    =
  let bytes = protobuf ~file "encode" (package ^ "." ^ name ^ "Request") input in
  match run (raw ?headers ~service port name bytes) with
  | Ok (Some data, status) when Grpc.Status.code status = Grpc.Status.OK ->
      protobuf ~file "decode" (package ^ "." ^ name ^ "Response") data
  | Ok (_, status) -> failwith (Grpc.Status.show status)
  | Error _ -> failwith "gRPC transport error"

let denied ?(headers = []) ?service port name code =
  match run (raw ~headers ?service port name "") with
  | Ok (_, status) -> assert (Grpc.Status.code status = code)
  | Error `Not_found when code = Grpc.Status.Unimplemented -> ()
  | Error status -> failwith ("unexpected HTTP status " ^ H2.Status.to_string status)

let value body field =
  let re = Str.regexp (field ^ ": \"\\([^\"]+\\)\"") in
  ignore (Str.search_forward re body 0);
  Str.matched_group 1 body
