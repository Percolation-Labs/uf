open Common

(* Published numbers are identities, including fields no longer in the schema. *)
type field = { name : string; number : int; kind : string; active : bool }
type t = { mutable scopes : (string * field list) list; mutable seen : string list }
let path = "uf-proto.lock"

let decode json =
  if member "version" json <> `Int 1 then fail "Unsupported %s version" path;
  member "scopes" json |> to_assoc
  |> List.map (fun (scope, fields) ->
         let fields = to_list fields |> List.map (fun field ->
             { name = lookup "name" field; number = member "number" field |> to_int;
               kind = lookup "kind" field; active = member "active" field |> to_bool }) in
         let unique f = List.length fields = List.length (List.sort_uniq compare (List.map f fields)) in
         if not (unique (fun f -> f.name) && unique (fun f -> f.number))
            || List.exists (fun f -> f.number < 0 || f.number > 536870911
                || (f.number >= 19000 && f.number <= 19999)) fields then
           fail "Invalid protobuf identities in %s: %s" path scope;
         (scope, fields))

let load () = { scopes = (if Sys.file_exists path then decode (json path) else []); seen = [] }

let fields t scope ~first definitions =
  if List.mem scope t.seen then fail "Duplicate protobuf type %s" scope;
  t.seen <- scope :: t.seen;
  if List.length definitions <> List.length (List.sort_uniq compare (List.map fst definitions)) then
    fail "Colliding protobuf fields in %s" scope;
  let old = Option.value (List.assoc_opt scope t.scopes) ~default:[] in
  if List.exists (fun f -> f.number < first) old then fail "Invalid field number in %s" scope;
  let next = ref (List.fold_left (fun n f -> max n (f.number + 1)) first old) in
  let current = List.map (fun (name, kind) ->
      match List.find_opt (fun f -> f.name = name) old with
      | Some f when not f.active -> fail "%s.%s was removed; use a new field name" scope name
      | Some f when f.kind <> kind -> fail "%s.%s changed protobuf type (%s to %s); use a new field name" scope name f.kind kind
      | Some f -> f
      | None ->
          if !next >= 19000 && !next <= 19999 then next := 20000;
          if !next > 536870911 then fail "Protobuf field numbers exhausted in %s" scope;
          let field = { name; number = !next; kind; active = true } in
          incr next; field) definitions in
  let removed = List.filter (fun f -> not (List.mem_assoc f.name definitions)) old
      |> List.map (fun f -> { f with active = false }) in
  if first = 0 && List.exists (fun f -> f.number = 0) removed then
    fail "%s: retain the zero enum value for protobuf compatibility" scope;
  let all = List.sort (fun a b -> compare a.number b.number) (current @ removed) in
  t.scopes <- (scope, all) :: List.remove_assoc scope t.scopes;
  (List.filter (fun f -> f.active) all, removed)

(* A disabled transport does not delete its types. Follow the locked type graph
   so nested messages, enums and declared errors keep their wire identities. *)
let retain t roots =
  let rec visit name =
    List.iter (fun (scope, fields) ->
      let type_name = List.hd (List.rev (String.split_on_char '.' scope)) in
      if type_name = name && not (List.mem scope t.seen) then (
        t.seen <- scope :: t.seen;
        List.iter (fun field ->
          visit (List.hd (List.rev (String.split_on_char ' ' field.kind)))) fields)) t.scopes
  in
  List.iter visit roots

let reserve buf fields =
  List.iter (fun f ->
      Printf.bprintf buf "  reserved %d;\n  reserved %S;\n" f.number f.name) fields

let encode t =
  let scopes = List.sort compare t.scopes |> List.map (fun (scope, fields) ->
      (scope, `List (List.map (fun f -> `Assoc [
          ("name", `String f.name); ("number", `Int f.number); ("kind", `String f.kind);
          ("active", `Bool (f.active && List.mem scope t.seen)) ]) fields))) in
  `Assoc [ ("version", `Int 1); ("scopes", `Assoc scopes) ]

let diff baseline =
  let old = decode (json baseline) and current = decode (json path) in
  let changed = ref false in
  List.iter (fun (scope, fields) -> List.iter (fun f ->
      let now = Option.value (List.assoc_opt scope current) ~default:[] in
      let same = List.find_opt (fun n -> n.name = f.name) now in
      let issue = match same with
        | Some n when n.number <> f.number || n.kind <> f.kind -> Some "changed wire identity"
        | Some n when not f.active && n.active -> Some "reused a reserved field"
        | Some n when f.active && not n.active -> Some "removed"
        | None -> Some "lost wire identity"
        | _ -> None in
      Option.iter (fun issue -> changed := true;
          Printf.printf "! %s.%s %s\n" scope f.name issue) issue) fields) old;
  if !changed then exit 1 else print_endline "No protobuf identity changes detected"
