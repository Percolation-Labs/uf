open Ppxlib
open Ast_builder.Default

let expression key attrs =
  match List.filter (fun a -> a.attr_name.txt = key) attrs with
  | [] -> None
  | [ { attr_payload = PStr [ { pstr_desc = Pstr_eval (e, _); _ } ]; _ } ] -> Some e
  | a :: _ -> Location.raise_errorf ~loc:a.attr_loc "Expected one %s expression" key

let typed ~loc name topic =
  pexp_constraint ~loc topic
    (ptyp_constr ~loc
       { txt = Ldot (Lident "Topic", "t"); loc }
       [ ptyp_constr ~loc { txt = Lident name; loc } [] ])

let attach ~loc ~input ~output attrs entry =
  let entry =
    match (expression "subscribe" attrs, expression "subscription" attrs) with
    | None, None -> entry
    | Some topic, Some { pexp_desc = Pexp_constant (Pconst_string (name, _, _)); _ }
      when String.trim name <> "" ->
        [%expr
          Operation.subscribe ~name:[%e estring ~loc name] [%e typed ~loc input topic] [%e entry]]
    | _ -> Location.raise_errorf ~loc "Subscribe requires a topic and stable subscription name"
  in
  match expression "emit" attrs with
  | None -> entry
  | Some topic -> [%expr Operation.emit [%e typed ~loc output topic] [%e entry]]

let declaration context item d =
  let loc = d.ptype_loc and name = d.ptype_name.txt in
  let topic = Option.get (expression "topic" d.ptype_attributes) in
  let version =
    match expression "version" d.ptype_attributes with
    | Some ({ pexp_desc = Pexp_constant (Pconst_integer (n, None)); _ } as e)
      when match int_of_string_opt n with Some n -> n > 0 | _ -> false ->
        e
    | _ -> Location.raise_errorf ~loc "Topic requires a positive [@@version]"
  in
  (match d.ptype_kind with
  | Ptype_record _ when d.ptype_params = [] -> ()
  | _ -> Location.raise_errorf ~loc "Topic requires a named serializable record");
  let d =
    {
      d with
      ptype_attributes =
        List.filter
          (fun a -> not (List.mem a.attr_name.txt [ "topic"; "version" ]))
          d.ptype_attributes;
    }
  in
  let fn suffix = evar ~loc (name ^ suffix) in
  let label = "__uf_topic_" ^ name in
  let context = Option.value context ~default:[%expr Policy.empty] in
  let declarations =
    [ { item with pstr_desc = Pstr_type (Recursive, [ d ]) } ]
    @ [%str
        let [%p ppat_var ~loc { txt = name ^ "_topic"; loc }] =
          Topic.make ~name:[%e topic] ~version:[%e version]
            ~schema:(Ppx_deriving_jsonschema_runtime.json_schema [%e fn "_jsonschema"])
            [%e fn "_to_yojson"] [%e fn "_of_yojson"]

        let [%p ppat_var ~loc { txt = label; loc }] =
          Operation.publisher
            ~name:[%e estring ~loc ("publish_" ^ name)]
            ~policy:(Policy.apply [%e context] None Policy.default)
            [%e fn "_topic"]]
  in
  (name, label, declarations)
