let timed (c : Policy.context) work =
  match c.timeout with
  | None -> work ()
  | Some seconds -> Lwt_unix.with_timeout (float_of_int seconds) work

let run ?(stream = false) (c : Policy.context) args work =
  (match c.max_input_bytes with
  | Some n when String.length (Yojson.Safe.to_string args) > n -> raise (Remote.Rpc 413)
  | _ -> ());
  let gates = List.map (fun p -> p.Pool.gate) c.pools in
  let gates = if stream && !Limits.serving then Limits.streams :: gates else gates in
  if gates = [] && c.timeout = None then work () else timed c (fun () -> Limits.use gates work)
