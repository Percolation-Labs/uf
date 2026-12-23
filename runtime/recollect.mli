(** Typed topic delivery to a durable Recollect record. No I/O or environment lookup happens while
    constructing the handler. *)

val record :
  ?entity_type:string ->
  ?valid_to:('a -> int64 option) ->
  'a Topic.t ->
  key:('a -> string) ->
  valid_from:('a -> int64) ->
  'a ->
  (unit, string) result Lwt.t
(** Invoke only in a matching durable subscription delivery. The delivery's topic descriptor must
    match the supplied contract. The caller supplies stable key and valid-time mappings; entity type
    defaults to the topic name. Payload is the topic's encoded JSON, serialized with stable object
    ordering.

    Delivery-time configuration: UF_RECOLLECT_URL is an absolute HTTP(S) base URL;
    UF_RECOLLECT_NAMESPACE is a stable nonempty deployment/sink namespace; UF_RECOLLECT_TOKEN
    optionally supplies a bearer token. These values remain server-side. Requests go to the base
    URL's /v1/append path and include the active W3C [traceparent] header when tracing is active.
    URL credentials, query strings and fragments are refused. No redirects are followed.

    Each record declares its schema identity as [uf.topic:NAME@VERSION] from the delivery's topic
    descriptor and its author as the namespace and subscription, encoded without ambiguity. No read
    basis is declared.

    The request identity encodes namespace, subscription and event ID without ambiguity. Redelivery
    retains that identity; changing the mappings or namespace changes the intended storage contract
    and requires coordination. Half-open intervals require valid_to > valid_from when provided.

    Success requires HTTP 200 with a well-formed committed receipt, including nonempty
    lineage/stream, positive epoch/LSN/revision and an exact echoed request_id. Recollect must
    support request-bound append receipts. Network failures, timeouts, 429, 5xx and malformed
    receipts raise Remote.Rpc for existing job retry handling. Configuration/context errors and
    permanent HTTP failures return Error. Responses and requests are bounded by the shared Limits
    budgets and network delivery has a five-second deadline. Error messages never include tokens,
    endpoint credentials or remote response bodies. *)

(** Typed append-only log backed by Recollect (local .ufs/ or remote). Works directly in ordinary
    UF functions with zero PostgreSQL or Topic_delivery required. *)
module Log : sig
  type 'a t

  type receipt = {
    lineage : string;
    stream : string;
    epoch : int64;
    lsn : int64;
    rev : int64;
    commit_ts_ms : int64;
    deduplicated : bool;
  }

  type 'a entry = {
    key : string;
    position : int;
    rev : int64;
    lsn : int64;
    commit_ts_ms : int64;
    valid_from_ms : int64;
    valid_to_ms : int64 option;
    author : string;
    value : 'a;
  }

  type ref_edge = {
    edge_kind : string;
    target_type : string;
    target_key : string;
    target_rev : int64 option;
  }

  type error = Conflict of string | Failed of string

  type item
  (** An existential write item for heterogeneous atomic multi-record batches. *)

  val define :
    name:string ->
    version:int ->
    encode:('a -> Yojson.Safe.t) ->
    decode:(Yojson.Safe.t -> ('a, string) result) ->
    unit ->
    'a t

  val pack :
    ?request_id:string ->
    ?expected_rev:int64 ->
    ?expected_lsn:int64 ->
    ?valid_from_ms:int64 ->
    ?valid_to_ms:int64 ->
    ?refs:ref_edge list ->
    'a t ->
    key:string ->
    'a ->
    item

  val append :
    ?request_id:string ->
    ?expected_rev:int64 ->
    ?expected_lsn:int64 ->
    ?valid_from_ms:int64 ->
    ?valid_to_ms:int64 ->
    ?refs:ref_edge list ->
    'a t ->
    key:string ->
    'a ->
    (receipt, error) result Lwt.t

  val append_batch :
    ?atomic:bool ->
    item list ->
    (Yojson.Safe.t, error) result Lwt.t
  (** Commit multiple records in one request. With [~atomic:true] (default), all
      [expected_rev] / [expected_lsn] checks succeed together or 0 records commit
      and [Error (Conflict _)] is returned. *)

  val latest : 'a t -> key:string -> ('a entry option, string) result Lwt.t
  val after : 'a t -> key:string -> position:int -> limit:int -> ('a entry list, string) result Lwt.t
  val before : 'a t -> key:string -> position:int -> limit:int -> ('a entry list, string) result Lwt.t
  val keys : ?prefix:string -> ?limit:int -> 'a t -> (string list, string) result Lwt.t

  val graph :
    ?direction:string ->
    ?depth:int ->
    ?known_at:int64 ->
    ?valid_at:int64 ->
    ?edge_kinds:string list ->
    ?include_payload:bool ->
    entity_type:string ->
    key:string ->
    unit ->
    (Yojson.Safe.t, string) result Lwt.t
  (** Traverse UFS [/v1/graph] (direction ["out"], ["in"], or ["both"]) with
      bitemporal coordinates and native [ref_observations] drift diagnostics. *)

  val reconstruct :
    ?known_at:int64 ->
    ?valid_at:int64 ->
    ?policy:string ->
    unit ->
    (Yojson.Safe.t, string) result Lwt.t
  (** Query a bitemporal snapshot from UFS [/v1/reconstruct]. *)

  val replay :
    ?after_lsn:int64 ->
    ?limit:int ->
    unit ->
    (Yojson.Safe.t, string) result Lwt.t
  (** Replay committed frames from UFS [/v1/replay]. *)
end
