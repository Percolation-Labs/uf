type 'a t
(** Pure, bounded transformations executed as one durable job per input. Callbacks must be
    deterministic and free of I/O. Construction performs no I/O; OCaml cannot enforce callback
    purity or bound allocations inside a callback. *)

type sink

val from : 'a Topic.t -> 'a t
val filter : ('a -> bool) -> 'a t -> 'a t
val map : ('a -> 'b) -> 'a t -> 'b t
val filter_map : ('a -> 'b option) -> 'a t -> 'b t
val flat_map : ('a -> 'b list) -> 'a t -> 'b t

val publish : 'a Topic.t -> 'a t -> sink
(** Append a terminal declaration, without publishing anything. Each stage is limited to 128 values.
    Encoded outputs are limited to 8 KiB each and 64 KiB total. A callback exception or exceeded
    budget rejects the entire input. *)

val preview : sink -> Yojson.Safe.t -> (Yojson.Safe.t list, string) result
(** Evaluate the same transformations as a worker, without storage, authorization checks,
    checkpoints or publication. Results retain list order. This is local evaluation of trusted code,
    not a sandbox or a purity proof. *)

val operation :
  name:string ->
  subscription:string ->
  description:string ->
  scope:string ->
  policy:Policy.t ->
  sink ->
  Operation.t
(** Register one internal durable operation. Completion commits all outputs and its subscription
    checkpoint together, including zero outputs. *)
