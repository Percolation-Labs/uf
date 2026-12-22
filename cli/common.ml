module Json = Yojson.Safe
include Yojson.Safe.Util

let ( / ) = Filename.concat

let root =
  let self = Sys.argv.(0) in
  if Filename.basename self = "uf" then Filename.dirname self
  else Filename.dirname (Filename.dirname self)

let runtime = root / "runtime"
let server = ".uf/server"
let fail fmt = Printf.ksprintf failwith fmt
let read path = In_channel.with_open_bin path In_channel.input_all
let write path data = Out_channel.with_open_bin path (fun out -> output_string out data)
let json path = Json.from_string (read path)
let save path value = write path (Json.pretty_to_string value ^ "\n")
let lookup name obj = member name obj |> to_string
let default name fallback obj = match member name obj with `Null -> fallback | v -> to_string v
let has name obj = List.mem_assoc name (to_assoc obj)
let entries () = json ".uf/functions.json" |> to_list
let names obj = List.map fst (to_assoc obj)
let strings obj = List.map to_string (to_list obj)

(* Older catalogues predate explicit protocol sets. Preserve their semantics. *)
let protocols entry =
  let names =
    if has "protocols" entry then strings (member "protocols" entry)
    else "http" :: (if lookup "execution" entry = "stream" then []
      else "grpc" :: if member "mcp" entry = `Bool true then [ "mcp" ] else [])
  in
  List.sort_uniq compare names
let supports protocol entry = List.mem protocol (protocols entry)

let matches pattern value =
  Str.string_match (Str.regexp (pattern ^ "$")) value 0 && Str.match_end () = String.length value

let ident s = if matches "[a-z][a-z0-9_]*" s then s else fail "Unsupported identifier %S" s
let replace part by s = Str.global_substitute (Str.regexp_string part) (fun _ -> by) s
let argv args = Array.of_list args

let spawn ?(input = Unix.stdin) ?(out = Unix.stdout) ?(err = Unix.stderr)
    ?(env = Unix.environment ()) args =
  Unix.create_process_env (List.hd args) (argv args) env input out err

let rec waitpid flags pid =
  try Unix.waitpid flags pid with Unix.Unix_error (Unix.EINTR, _, _) -> waitpid flags pid

let wait pid = match snd (waitpid [] pid) with Unix.WEXITED n -> n | _ -> 1
let run ?label args =
  let status = wait (spawn args) in
  if status <> 0 then
    match (args, label, status) with
    | "opam" :: "exec" :: "--" :: _, Some name, 1 -> fail "%s failed" name
    | _, Some name, _ when List.hd args <> "opam" -> fail "%s failed" name
    | _ -> fail "%s failed" (List.hd args)

let stop pid =
  if fst (waitpid [ Unix.WNOHANG ] pid) = 0 then (
    (try Unix.kill pid Sys.sigterm with Unix.Unix_error (Unix.ESRCH, _, _) -> ());
    ignore (wait pid))

let capture ?(propagate = false) ?(error = false) ?(env = Unix.environment ()) ?(input = Unix.stdin) args =
  let rd, wr = Unix.pipe ~cloexec:true () in
  let pid =
    Fun.protect
      ~finally:(fun () -> Unix.close wr)
      (fun () -> if error then spawn ~env ~input ~err:wr args else spawn ~env ~input ~out:wr args)
  in
  let ic = Unix.in_channel_of_descr rd in
  let data = Fun.protect ~finally:(fun () -> close_in ic) (fun () -> In_channel.input_all ic) in
  let status = wait pid in
  if status <> (if error then 1 else 0) then (
    if propagate then exit status;
    fail "unexpected exit status from %s" (List.hd args));
  data

let with_input body f =
  let path, oc = Filename.open_temp_file "uf-" ".input" in
  Fun.protect
    ~finally:(fun () -> close_out_noerr oc)
    (fun () ->
      let fd = Unix.openfile path [ Unix.O_RDONLY; Unix.O_CLOEXEC ] 0 in
      Fun.protect
        ~finally:(fun () -> Unix.close fd)
        (fun () ->
          Unix.unlink path;
          output_string oc body;
          close_out oc;
          f fd))

let env changes =
  let keep binding = not (List.mem_assoc (List.hd (String.split_on_char '=' binding)) changes) in
  let added = List.filter_map (fun (k, v) -> Option.map (fun value -> k ^ "=" ^ value) v) changes in
  argv (added @ List.filter keep (Array.to_list (Unix.environment ())))

let request ?body ?(headers = []) ?(status = 200) token url =
  let open Lwt.Syntax in
  let headers =
    Cohttp.Header.of_list
      (("Authorization", "Bearer " ^ token) :: ("Content-Type", "application/json") :: headers)
  in
  let uri = Uri.of_string url in
  Lwt_main.run
    (Lwt_unix.with_timeout 15. (fun () ->
         let* res, body =
           match body with
           | None -> Cohttp_lwt_unix.Client.get ~headers uri
           | Some data ->
               Cohttp_lwt_unix.Client.post ~headers
                 ~body:(Cohttp_lwt.Body.of_string (Json.to_string data))
                 uri
         in
         let+ raw = Cohttp_lwt.Body.to_string body in
         let code = Cohttp.Response.status res |> Cohttp.Code.code_of_status in
         if code <> status then fail "Expected HTTP %d, got %d" status code;
         raw))
