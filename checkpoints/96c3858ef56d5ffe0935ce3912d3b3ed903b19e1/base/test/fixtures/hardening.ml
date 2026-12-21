
let%universal hold : order -> (total, string) result =
 fun q ->
  if q.price < 0 then failwith "private handler detail";
  let path = string_of_int q.units in
  Out_channel.with_open_text path (fun _ -> ());
  while not (Sys.file_exists ("release-" ^ path)) do Unix.sleepf 0.02 done;
  calculate q
[@@description "Hold one slot until released."]
[@@scope "quote:read"]

let%universal pause : order -> (total, string) result Lwt.t =
 fun q ->
  Out_channel.with_open_text ("pause-" ^ string_of_int q.units) (fun _ -> ());
  let rec loop () =
    if Sys.file_exists "resume" then Lwt.return (calculate q)
    else Lwt.bind (Lwt_unix.sleep 0.05) loop in
  loop ()
[@@description "Hold a cooperative request."]
[@@scope "quote:read"]

let%universal broken : order -> (total Seq.t, string) result =
 fun q -> Ok (Seq.init 2 (fun i -> if i = 1 then failwith "private stream detail" else { amount=q.units }))
[@@description "Throw after the first row."]
[@@scope "quote:read"]
[@@execution Stream]

type large = { data : string }
let%universal large : order -> (large, string) result =
 fun q -> Ok { data = String.make q.units 'x' }
[@@description "Generate a sized response."]
[@@scope "quote:read"]
