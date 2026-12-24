open Common

let missing a b = List.filter (fun k -> not (List.mem k b)) a

let rec inputs warn path before after =
  if member "type" before <> member "type" after then warn (path ^ " changed type")
  else
    match lookup "type" before with
    | "object" ->
        let required obj = member "required" obj |> strings in
        List.iter
          (fun k -> warn (path ^ "." ^ k ^ " now required"))
          (missing (required after) (required before));
        let fields = member "properties" after in
        List.iter
          (fun (k, v) ->
            let next = path ^ "." ^ k in
            if has k fields then inputs warn next v (member k fields) else warn (next ^ " removed"))
          (member "properties" before |> to_assoc)
    | "array" -> inputs warn (path ^ "[]") (member "items" before) (member "items" after)
    | _ ->
        if
          has "enum" after
          && ((not (has "enum" before))
             || missing (strings (member "enum" before)) (strings (member "enum" after)) <> [])
        then warn (path ^ " narrowed enum")

let diff path =
  let load file = json file |> to_list |> List.map (fun e -> (lookup "name" e, e)) in
  let old = load path and current = load ".uf/functions.json" and changed = ref false in
  let warn msg =
    changed := true;
    print_endline ("! " ^ msg)
  in
  List.iter
    (fun (name, _) -> if not (List.mem_assoc name old) then print_endline ("+ " ^ name))
    current;
  List.iter
    (fun (name, before) ->
      match List.assoc_opt name current with
      | None -> warn (name ^ " removed")
      | Some after ->
          if protocols before <> protocols after then warn (name ^ " changed protocols");
          List.iter
            (fun k ->
              let prev = if k = "errors" && not (has k before) then `List [] else member k before in
              if not (Json.equal prev (member k after)) then warn (name ^ " changed " ^ k))
            [ "topic"; "subscription"; "emits"; "scope"; "resources"; "execution"; "approval"; "output"; "errors" ];
          List.iter
            (fun k ->
              if member k before = `Bool true && member k after <> `Bool true then
                warn (name ^ " removed " ^ k ^ " access"))
            [ "mcp"; "agent" ];
          inputs warn (name ^ ".input") (member "input" before) (member "input" after))
    old;
  if !changed then exit 1 else print_endline "No breaking changes detected"

let diff_events path =
  let before = json path and after = json ".uf/events.json" and changed = ref false in
  List.iter (fun section ->
    let key e = if section = "topics" then lookup "name" (member "topic" e) else lookup "name" e in
    let rows doc = member section doc |> to_list |> List.map (fun e -> key e,e) in
    let old = rows before and current = rows after in
    List.iter (fun (name,entry) -> match List.assoc_opt name current with
      | Some value when Json.equal entry value -> ()
      | _ -> changed := true; Printf.printf "! %s %s changed or removed\n" section name) old;
    List.iter (fun (name,_) -> if not (List.mem_assoc name old) then
      Printf.printf "+ %s %s\n" section name) current) ["topics";"subscriptions"];
  if !changed then exit 1 else print_endline "No event contract changes detected"

let watch port =
  let stamp () =
    let extras =
      Sys.readdir "." |> Array.to_list
      |> List.filter (fun f ->
          (Filename.check_suffix f ".ml" || Filename.check_suffix f ".mli")
          && not (Sys.is_directory f))
      |> List.sort compare
    in
    let watched =
      List.sort_uniq compare
        ([ "functions.ml"; "policies.ml"; "uf.json"; "uf.lock"; "requests.json" ] @ extras)
    in
    List.map
      (fun f -> (f, if Sys.file_exists f then (Unix.stat f).Unix.st_mtime else 0.))
      watched
  in
  let child = ref None and previous = ref [] in
  let cleanup () =
    Option.iter stop !child;
    child := None
  in
  List.iter
    (fun s -> Sys.set_signal s (Sys.Signal_handle (fun _ -> raise Sys.Break)))
    [ Sys.sigterm; Sys.sigint ];
  Fun.protect ~finally:cleanup (fun () ->
      while true do
        let current = stamp () in
        if current <> !previous then (
          cleanup ();
          previous := current;
          if wait (spawn [ Sys.argv.(0); "build" ]) = 0 then
            child := Some (spawn [ Sys.argv.(0); "serve"; "--port"; port ])
          else prerr_endline "Build failed. Waiting for edits.");
        Option.iter
          (fun pid ->
            if fst (waitpid [ Unix.WNOHANG ] pid) <> 0 then (
              child := None;
              failwith "Development server exited"))
          !child;
        Unix.sleepf 0.5
      done)
