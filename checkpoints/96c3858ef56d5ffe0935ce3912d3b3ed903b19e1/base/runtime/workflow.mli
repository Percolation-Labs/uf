type 'a t
(** Pure composition of typed calls. Only step handlers may perform effects. *)

type failure = Rejected | Exhausted | Lease_expired | Output_limit

val return : 'a -> 'a t
val ( let* ) : 'a t -> ('a -> 'b t) -> 'b t
val both : 'a t -> 'b t -> ('a * 'b) t
val ( and* ) : 'a t -> 'b t -> ('a * 'b) t

val map : concurrency:int -> ('a -> 'b t) -> 'a list -> 'b list t
(** The map joins in input order. Collect additionally preserves per-item failures. *)

val collect : concurrency:int -> ('a -> 'b t) -> 'a list -> ('b, failure) result list t
val attempt : 'a t -> ('a, failure) result t
val recover : 'a t -> with_:(failure -> 'a t) -> 'a t

type json = Yojson.Safe.t
(** Compiler and worker boundary. *)

type task = {
  key : string;
  op : string;
  input : json;
  deps : string list;
  group : string;
  width : int;
}

type plan = Schedule of task list | Complete of json | Failed of failure

val task : string -> ('a -> json) -> (json -> ('b, string) result) -> 'a -> 'b t
val plan : ('a -> json) -> (string * json) list -> 'a t -> plan
