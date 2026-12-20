open Lwt.Syntax

let reject reqd code message =
  Grpc_lwt.Server.Rpc.unary
    ~f:(fun _ -> Lwt.return (Grpc.Status.v ~message code, None))
    reqd

let serve port =
  let address = Unix.ADDR_INET (Unix.inet_addr_loopback, port) in
  let request_handler _ reqd =
    let request = H2.Reqd.request reqd in
    let authorization = H2.Headers.get request.headers "authorization" in
    Lwt.async (fun () ->
        match authorization with
        | Some header when String.starts_with ~prefix:"Bearer " header ->
            let token = String.sub header 7 (String.length header - 7) in
            Lwt.catch
              (fun () ->
                let* actor = Auth.verify token in
                match actor with
                | None -> reject reqd Grpc.Status.Unauthenticated "Unauthorized"
                | Some actor ->
                    let entries = Registry.public (Registry.all "") in
                    let* visible = Registry.visible token actor in
                    Grpc_lwt.Server.Service.handle_request
                      (Grpc_generated.make_service actor entries visible) reqd;
                    Lwt.return_unit)
              (function
                | Limits.Busy -> reject reqd Grpc.Status.Resource_exhausted "Server busy"
                | Lwt_unix.Timeout -> reject reqd Grpc.Status.Deadline_exceeded "Request timed out"
                | _ -> reject reqd Grpc.Status.Internal "Execution failed")
        | _ -> reject reqd Grpc.Status.Unauthenticated "Unauthorized")
  in
  let error_handler _ ?request:_ _ _respond = () in
  let connection_handler peer socket =
    H2_lwt_unix.Server.create_connection_handler ~request_handler ~error_handler peer socket
  in
  let+ _server = Lwt_io.establish_server_with_client_socket address connection_handler in
  ()
