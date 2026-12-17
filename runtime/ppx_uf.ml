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

let declaration group b =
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
  let optional key fallback =
    if List.exists (fun a -> a.attr_name.txt = key) b.pvb_attributes then attr key
    else estring ~loc fallback
  in
  let fn n suffix = evar ~loc (n ^ suffix) in
  let schema n = [%expr Ppx_deriving_jsonschema_runtime.json_schema [%e fn n "_jsonschema"]] in
  let entry =
    [%expr
      Operation.make ~group:[%e optional "group" group] ~name:[%e optional "operation_id" name]
        ~description:[%e attr "description"] ~scope:[%e attr "scope"] ~input:[%e schema input]
        ~output:[%e schema output] [%e fn input "_of_yojson"] [%e fn output "_to_yojson"]
        (Operation.sync [%e evar ~loc name])]
  in
  let plain =
    {
      b with
      pvb_attributes =
        List.filter
          (fun a ->
            not (List.mem a.attr_name.txt [ "description"; "scope"; "operation_id"; "group" ]))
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

let rec collect group items =
  let types = ref [] and entries = ref [] and names = ref [] in
  let replace item =
    match item.pstr_desc with
    | Pstr_extension
        ( ({ txt = "universal"; loc }, PStr [ { pstr_desc = Pstr_value (Nonrecursive, [ b ]); _ } ]),
          _ ) ->
        let name, records, plain, entry = declaration group b in
        if List.mem name !names then Location.raise_errorf ~loc "Duplicate function %s" name;
        names := name :: !names;
        types := records @ !types;
        let label = "__uf_" ^ name in
        entries := [%expr [ [%e evar ~loc label] ]] :: !entries;
        [
          plain;
          pstr_value ~loc Nonrecursive
            [ value_binding ~loc ~pat:(ppat_var ~loc { txt = label; loc }) ~expr:entry ];
        ]
    | Pstr_module
        ({
           pmb_name = { txt = Some name; loc };
           pmb_expr = { pmod_desc = Pmod_structure body; _ } as expr;
           _;
         } as binding) ->
        let body, has_exports = collect name body in
        if has_exports then entries := evar ~loc (name ^ ".uf_exports") :: !entries;
        [
          {
            item with
            pstr_desc =
              Pstr_module { binding with pmb_expr = { expr with pmod_desc = Pmod_structure body } };
          };
        ]
    | _ -> [ item ]
  in
  let body = List.concat_map replace items in
  if !entries = [] then (items, false)
  else
    let decorate item =
      match item.pstr_desc with
      | Pstr_type (flag, ds) ->
          { item with pstr_desc = Pstr_type (flag, List.map (derive !types) ds) }
      | _ -> item
    in
    let loc = (List.hd items).pstr_loc in
    ( List.map decorate body
      @ [%str let uf_exports = Stdlib.List.concat [%e elist ~loc (List.rev !entries)]],
      true )

let expand items = fst (collect "General" items)
let () = Driver.register_transformation "uf" ~preprocess_impl:expand
