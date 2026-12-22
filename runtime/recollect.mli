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
