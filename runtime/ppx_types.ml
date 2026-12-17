open Ppxlib
open Ast_builder.Default

let dependencies items roots =
  let defs = Hashtbl.create 16 and seen = Hashtbl.create 16 in
  List.iter
    (fun item ->
      match item.pstr_desc with
      | Pstr_type (_, ds) -> List.iter (fun d -> Hashtbl.replace defs d.ptype_name.txt d) ds
      | _ -> ())
    items;
  let external_types = ref [] in
  let rec visit name =
    match Hashtbl.find_opt defs name with
    | Some d when not (Hashtbl.mem seen name) ->
        Hashtbl.add seen name ();
        let walk =
          object
            inherit Ast_traverse.iter as super

            method! core_type t =
              (match t.ptyp_desc with Ptyp_constr ({ txt = Lident n; _ }, _) -> visit n | _ -> ());
              super#core_type t
          end
        in
        walk#type_declaration d
    | None -> external_types := name :: !external_types
    | _ -> ()
  in
  List.iter visit roots;
  (Hashtbl.mem seen, !external_types)

let optional field =
  match field.pld_type with
  | [%type: [%t? _] option] ->
      let loc = field.pld_loc in
      let attr = attribute ~loc ~name:{ txt = "default"; loc } ~payload:(PStr [%str None]) in
      { field with pld_attributes = attr :: field.pld_attributes }
  | _ -> field

let derive d =
  let loc = d.ptype_loc in
  let attr =
    attribute ~loc ~name:{ txt = "deriving"; loc } ~payload:(PStr [%str yojson, jsonschema])
  in
  let kind =
    match d.ptype_kind with
    | Ptype_record fields -> Ptype_record (List.map optional fields)
    | kind -> kind
  in
  { d with ptype_kind = kind; ptype_attributes = attr :: d.ptype_attributes }

(* The standard deriver represents a nullary constructor as ["Tag"].
   Adapt it once, before deriving any records that refer to the enum. *)
let enum d constructors =
  let loc = d.ptype_loc in
  let name suffix = d.ptype_name.txt ^ suffix in
  let pat suffix = ppat_var ~loc { txt = name suffix; loc } in
  let values =
    elist ~loc (List.map (fun c -> [%expr `String [%e estring ~loc c.pcd_name.txt]]) constructors)
  in
  [%str
    let [%p pat "_to_yojson"] =
     fun v ->
      match [%e evar ~loc (name "_to_yojson")] v with
      | `List [ tag ] -> tag
      | _ -> invalid_arg "Invalid enum"

    let [%p pat "_of_yojson"] = fun v -> [%e evar ~loc (name "_of_yojson")] (`List [ v ])
    let [%p pat "_jsonschema"] = `Assoc [ ("type", `String "string"); ("enum", `List [%e values]) ]]

let decorate needed item =
  match item.pstr_desc with
  | Pstr_type (flag, [ d ]) when needed d.ptype_name.txt -> (
      let decl = { item with pstr_desc = Pstr_type (flag, [ derive d ]) } in
      match d.ptype_kind with
      | Ptype_variant cs when List.for_all (fun c -> c.pcd_args = Pcstr_tuple []) cs ->
          decl :: enum d cs
      | _ -> [ decl ])
  | Pstr_type (_, ds) when List.exists (fun d -> needed d.ptype_name.txt) ds ->
      Location.raise_errorf ~loc:item.pstr_loc
        "Declare contract types separately in dependency order"
  | _ -> [ item ]
