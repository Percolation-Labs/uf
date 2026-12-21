open Lwt.Syntax

let reject reqd code message =
  Grpc_lwt.Server.Rpc.unary ~f:(fun _ -> Lwt.return (Grpc.Status.v ~message code, None)) reqd

let discovery_path = "/uf.discovery.v1.Discovery/List"

let discover entries reqd =
  let module D = Discovery.Uf.Discovery.V1 in
  Grpc_lwt.Server.Rpc.unary reqd ~f:(fun bytes ->
      if String.length bytes > Limits.request_bytes then
        Lwt.return (Grpc.Status.v Grpc.Status.Resource_exhausted, None)
      else
        match D.ListRequest.from_proto (Ocaml_protoc_plugin.Reader.create bytes) with
        | Error _ -> Lwt.return (Grpc.Status.v Grpc.Status.Invalid_argument, None)
        | Ok _ ->
            let functions =
              Registry.for_protocol Grpc entries
              |> List.map (fun (t : Operation.t) ->
                  D.Function.make ~name:t.name ~description:t.description ~scopes:t.scopes ())
            in
            let response =
              D.ListResponse.make ~functions () |> D.ListResponse.to_proto
              |> Ocaml_protoc_plugin.Writer.contents
            in
            if String.length response > Limits.response_bytes then
              Lwt.return (Grpc.Status.v Grpc.Status.Resource_exhausted, None)
            else Lwt.return (Grpc.Status.v Grpc.Status.OK, Some response))

let serve port =
  let address = Unix.ADDR_INET (Unix.inet_addr_loopback, port) in
  let request_handler _ reqd =
    let request = H2.Reqd.request reqd in
    let authorization = H2.Headers.get request.headers "authorization" in
    Lwt.async (fun () ->
        Trace.with_parent (H2.Headers.get request.headers "traceparent") (fun () ->
            match authorization with
            | Some header when String.starts_with ~prefix:"Bearer " header ->
                let token = String.sub header 7 (String.length header - 7) in
                Lwt.catch
                  (fun () ->
                    let* actor = Auth.verify token in
                    match actor with
                    | None -> reject reqd Grpc.Status.Unauthenticated "Unauthorized"
                    | Some actor ->
                        let entries = Registry.for_protocol Grpc (Registry.all "") in
                        let* visible = Registry.visible token actor in
                        let visible = Registry.for_protocol Grpc visible in
                        if request.target = discovery_path then discover visible reqd
                        else if String.starts_with ~prefix:"/uf.v1.Functions/" request.target then (
                          Grpc_lwt.Server.Service.handle_request
                            (Grpc_generated.make_service actor entries visible)
                            reqd;
                          Lwt.return_unit)
                        else reject reqd Grpc.Status.Unimplemented "Unknown service")
                  (function
                    | Limits.Busy -> reject reqd Grpc.Status.Resource_exhausted "Server busy"
                    | Lwt_unix.Timeout ->
                        reject reqd Grpc.Status.Deadline_exceeded "Request timed out"
                    | _ -> reject reqd Grpc.Status.Internal "Execution failed")
            | None when request.target = discovery_path && List.mem "grpc" Page.anonymous_discovery
              ->
                discover (Registry.public (Registry.all "")) reqd
            | _ -> reject reqd Grpc.Status.Unauthenticated "Unauthorized"))
  in
  let error_handler _ ?request:_ _ _respond = () in
  let connection_handler peer socket =
    H2_lwt_unix.Server.create_connection_handler ~request_handler ~error_handler peer socket
  in
  let+ _server = Lwt_io.establish_server_with_client_socket address connection_handler in
  ()
