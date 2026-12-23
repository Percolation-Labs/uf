open Lwt.Syntax

type message_payload = { body : string } [@@deriving yojson]
type note_payload = { content : string } [@@deriving yojson]

let message_log =
  Recollect.Log.define ~name:"messages" ~version:1 ~encode:message_payload_to_yojson
    ~decode:message_payload_of_yojson ()

let note_log =
  Recollect.Log.define ~name:"notes" ~version:1 ~encode:note_payload_to_yojson
    ~decode:note_payload_of_yojson ()

type post_message_input = { room : string; body : string }
type posted_message = { room : string; position : int; rev : int; author : string; body : string }

let%universal post_message : post_message_input -> (posted_message, string) result Lwt.t =
 fun q ->
  if String.trim q.room = "" || String.trim q.body = "" then
    Lwt.return (Error "room and body must be nonempty")
  else
    let+ res = Recollect.Log.append message_log ~key:q.room { body = q.body } in
    match res with
    | Ok r ->
        let author = Option.value (Auth.subject ()) ~default:"local" in
        Ok
          {
            room = q.room;
            position = Int64.to_int r.rev;
            rev = Int64.to_int r.rev;
            author;
            body = q.body;
          }
    | Error (Recollect.Log.Conflict msg) -> Error ("conflict: " ^ msg)
    | Error (Recollect.Log.Failed msg) -> Error msg
[@@description "Post a message to a conversation room."]
[@@scope "conversations:write"]

type list_messages_input = {
  room : string;
  after : int option;
  before : int option;
  limit : int option;
}

type message_entry = { position : int; rev : int; author : string; body : string }
type messages_response = { room : string; messages : message_entry list }

let%universal list_messages : list_messages_input -> (messages_response, string) result Lwt.t =
 fun q ->
  let limit = Option.value q.limit ~default:50 in
  let+ res =
    match q.before with
    | Some pos -> Recollect.Log.before message_log ~key:q.room ~position:pos ~limit
    | None ->
        let position = Option.value q.after ~default:0 in
        Recollect.Log.after message_log ~key:q.room ~position ~limit
  in
  Result.map
    (fun entries ->
      {
        room = q.room;
        messages =
          List.map
            (fun (e : message_payload Recollect.Log.entry) ->
              {
                position = e.position;
                rev = Int64.to_int e.rev;
                author = e.author;
                body = e.value.body;
              })
            entries;
      })
    res
[@@description "List messages in a conversation room."]
[@@scope "conversations:read"]

type list_rooms_input = { prefix : string option; limit : int option }
type rooms_response = { rooms : string list }

let%universal list_rooms : list_rooms_input -> (rooms_response, string) result Lwt.t =
 fun q ->
  let+ res = Recollect.Log.keys ?prefix:q.prefix ?limit:q.limit message_log in
  Result.map (fun rooms -> { rooms }) res
[@@description "List conversation rooms."]
[@@scope "conversations:read"]

type save_note_input = { room : string; content : string; expected_rev : int option }
type saved_note = { room : string; rev : int; author : string; content : string }
type note_error = Version_conflict of string | Storage_error of string

let%universal save_note : save_note_input -> (saved_note, note_error) result Lwt.t =
 fun q ->
  let expected_rev = Option.map Int64.of_int q.expected_rev in
  let+ res = Recollect.Log.append ?expected_rev note_log ~key:q.room { content = q.content } in
  match res with
  | Ok r ->
      let author = Option.value (Auth.subject ()) ~default:"local" in
      Ok { room = q.room; rev = Int64.to_int r.rev; author; content = q.content }
  | Error (Recollect.Log.Conflict msg) -> Error (Version_conflict msg)
  | Error (Recollect.Log.Failed msg) -> Error (Storage_error msg)
[@@description "Save a room note with optional optimistic concurrency (expected_rev)."]
[@@scope "conversations:write"]

type get_note_input = { room : string }

type note_response = {
  room : string;
  rev : int option;
  author : string option;
  content : string option;
}

let%universal get_note : get_note_input -> (note_response, string) result Lwt.t =
 fun q ->
  let+ res = Recollect.Log.latest note_log ~key:q.room in
  Result.map
    (function
      | None -> { room = q.room; rev = None; author = None; content = None }
      | Some (e : note_payload Recollect.Log.entry) ->
          {
            room = q.room;
            rev = Some (Int64.to_int e.rev);
            author = Some e.author;
            content = Some e.value.content;
          })
    res
[@@description "Get the latest note for a room."]
[@@scope "conversations:read"]
