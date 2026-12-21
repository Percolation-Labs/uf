open Lwt.Syntax

(* Only retry polling. A lost reply may hide a committed claim or finish. *)
let transient = function Remote.Rpc (502 | 503 | 504) | Lwt_unix.Timeout -> true | _ -> false

let with_stop work =
  let stopped, stop = Lwt.wait () in
  let stopping () = not (Lwt.is_sleeping stopped) in
  let signal _ = if not (stopping ()) then Lwt.wakeup_later stop () in
  let handlers = List.map (fun s -> Lwt_unix.on_signal s signal) [ Sys.sigint; Sys.sigterm ] in
  Lwt.finalize
    (fun () -> work stopped)
    (fun () ->
      List.iter Lwt_unix.disable_signal_handler handlers;
      Lwt.return_unit)

let loop stopped once =
  let stopping () = not (Lwt.is_sleeping stopped) in
  let rng = Random.State.make_self_init () in
  let rec loop backoff =
    if stopping () then Lwt.return (`Assoc [])
    else
      let* delay, next =
        Lwt.try_bind once
          (fun result -> Lwt.return ((if result = `Assoc [] then 0.5 else 0.), 0.5))
          (fun exn ->
            if transient exn then (
              prerr_endline "uf: worker dependency unavailable, backing off";
              Lwt.return (backoff *. (0.5 +. Random.State.float rng 0.5), min 15. (2. *. backoff)))
            else Lwt.fail exn)
      in
      let* () = Lwt.pick [ Lwt.protected stopped; Lwt_unix.sleep delay ] in
      loop next
  in
  loop 0.5

let run once = with_stop (fun stopped -> loop stopped once)

let pool ~size ~stopped once =
  if size < 0 || size > 32 then invalid_arg "Consumer count must be 0..32";
  Lwt.join (List.init size (fun _ -> Lwt.map ignore (loop stopped once)))
