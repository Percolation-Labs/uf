(** Typed event contracts. Declarations perform no I/O. *)

type descriptor = { name : string; version : int; schema : Yojson.Safe.t }
type 'a t

val make :
  name:string ->
  version:int ->
  schema:Yojson.Safe.t ->
  ('a -> Yojson.Safe.t) ->
  (Yojson.Safe.t -> ('a, string) result) ->
  'a t
(** A stable name, positive version and record schema are required. *)

val descriptor : 'a t -> descriptor
val describe : descriptor -> Yojson.Safe.t
val encode : 'a t -> 'a -> Yojson.Safe.t
val decode : 'a t -> Yojson.Safe.t -> ('a, string) result

type receipt = { event_id : string; topic : string; version : int; position : string }

val receipt_to_yojson : receipt -> Yojson.Safe.t
val receipt_of_yojson : Yojson.Safe.t -> (receipt, string) result
val receipt_jsonschema : Yojson.Safe.t
