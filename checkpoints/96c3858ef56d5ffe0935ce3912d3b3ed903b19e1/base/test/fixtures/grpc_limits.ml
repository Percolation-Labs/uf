
type request = { id : int; data : string }
type response = { data : string }
let single = Pool.named "single" ~concurrency:1 ~timeout:10
let wait q =
  Out_channel.with_open_text (string_of_int q.id) (fun _ -> ());
  let rec loop () =
    if Sys.file_exists "release" then Lwt.return (Ok { data = q.data })
    else Lwt.bind (Lwt_unix.sleep 0.01) loop in
  loop ()
let%universal pause : request -> (response, string) result Lwt.t = wait
[@@description "Hold a request until released."] [@@scope "quote:read"]
let%universal limited : request -> (response, string) result Lwt.t = wait
[@@description "Hold one shared slot."] [@@scope "quote:read"] [@@pool single]
let%universal small : request -> (response, string) result =
 fun q -> Ok { data = q.data }
[@@description "Limit decoded input."] [@@scope "quote:read"] [@@max_input_bytes 128]
let%universal large : request -> (response, string) result =
 fun q -> Ok { data = String.make q.id 'x' }
[@@description "Size the encoded response."] [@@scope "quote:read"]
