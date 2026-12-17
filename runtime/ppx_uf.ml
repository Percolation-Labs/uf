open Ppxlib
open Ast_builder.Default

let literal ~loc key attrs =
  match List.filter (fun a -> a.attr_name.txt = key) attrs with
  | [
   {
     attr_payload =
       PStr
         [
           {
             pstr_desc = Pstr_eval ({ pexp_desc = Pexp_constant (Pconst_string (s, _, _)); _ }, _);
             _;
           };
         ];
     _;
   };
  ]
    when String.trim s <> "" ->
      estring ~loc s
  | _ -> Location.raise_errorf ~loc "Expected one nonempty [@@@@%s \"...\"]" key

let declaration b =
  let loc = b.pvb_loc in
  let invalid () =
    Location.raise_errorf ~loc
      "Expected let%%universal name : input -> (output, string) result = handler"
  in
  let named = function
    | { ptyp_desc = Ptyp_constr ({ txt = Lident name; _ }, []); _ } -> name
    | _ -> invalid ()
  in
  let name, input, output =
    match (b.pvb_pat.ppat_desc, b.pvb_constraint) with
    | Ppat_var n, Some (Pvc_constraint { typ = [%type: [%t? i] -> ([%t? o], string) result]; _ }) ->
        (n.txt, named i, named o)
    | _ -> invalid ()
  in
  let attr key = literal ~loc key b.pvb_attributes in
  let fn n suffix = evar ~loc (n ^ suffix) in
  let schema n = [%expr Ppx_deriving_jsonschema_runtime.json_schema [%e fn n "_jsonschema"]] in
  let entry =
    [%expr
      Operation.make ~name:[%e estring ~loc name] ~description:[%e attr "description"]
        ~scope:[%e attr "scope"] ~input:[%e schema input] ~output:[%e schema output]
        [%e fn input "_of_yojson"] [%e fn output "_to_yojson"]
        (Operation.sync [%e evar ~loc name])]
  in
  let plain =
    {
      b with
      pvb_attributes =
        List.filter
          (fun a -> not (List.mem a.attr_name.txt [ "description"; "scope" ]))
          b.pvb_attributes;
    }
  in
  (name, [ input; output ], pstr_value ~loc Nonrecursive [ plain ], entry)

let derive types d =
  if not (List.mem d.ptype_name.txt types) then d
  else
    let loc = d.ptype_loc in
    let attr =
      attribute ~loc ~name:{ txt = "deriving"; loc } ~payload:(PStr [%str yojson, jsonschema])
    in
    { d with ptype_attributes = attr :: d.ptype_attributes }

let expand items =
  let types = ref [] and entries = ref [] in
  let replace item =
    match item.pstr_desc with
    | Pstr_extension
        ( ({ txt = "universal"; loc }, PStr [ { pstr_desc = Pstr_value (Nonrecursive, [ b ]); _ } ]),
          _ ) ->
        let name, records, plain, entry = declaration b in
        if List.mem_assoc name !entries then Location.raise_errorf ~loc "Duplicate function %s" name;
        types := records @ !types;
        let label = "__uf_" ^ name in
        entries := (name, evar ~loc label) :: !entries;
        [
          plain;
          pstr_value ~loc Nonrecursive
            [ value_binding ~loc ~pat:(ppat_var ~loc { txt = label; loc }) ~expr:entry ];
        ]
    | _ -> [ item ]
  in
  let body = List.concat_map replace items in
  if !entries = [] then items
  else
    let decorate item =
      match item.pstr_desc with
      | Pstr_type (flag, ds) ->
          { item with pstr_desc = Pstr_type (flag, List.map (derive !types) ds) }
      | _ -> item
    in
    let loc = (List.hd items).pstr_loc in
    List.map decorate body @ [%str let uf_exports = [%e elist ~loc (List.rev_map snd !entries)]]

let () = Driver.register_transformation "uf" ~preprocess_impl:expand
