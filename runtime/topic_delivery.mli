(** Trusted context for one asynchronous subscribed job invocation. *)
type t = {
  event_id : string;
  topic : Topic.descriptor;
  subscription : string;
}

val current : unit -> t option
(** None for ordinary calls/jobs. Read from the Lwt event loop, not a detached
    synchronous handler. Context belongs to the invocation, never to payload. *)

val with_job :
  subscription:(string * Topic.descriptor) option -> Yojson.Safe.t ->
  (unit -> 'a Lwt.t) -> 'a Lwt.t
(** Worker-only boundary. Validate delivery/topic/subscription metadata against
    the registered operation. Bind with Lwt.with_value; bind None for ordinary
    jobs and restore previous context on return, exception or cancellation.
    Malformed/mismatched delivery metadata fails before invoking the handler. *)
