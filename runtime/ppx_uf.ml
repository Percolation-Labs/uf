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

let policy ~loc inherited attrs =
  let get key fallback =
    match List.filter (fun a -> a.attr_name.txt = key) attrs with
    | [] -> fallback
    | [ { attr_payload = PStr [ { pstr_desc = Pstr_eval (e, _); _ } ]; _ } ] -> e
    | [ { attr_payload = PStr []; _ } ] when List.mem key [ "agent"; "idempotent" ] -> [%expr true]
    | _ -> Location.raise_errorf ~loc "Invalid or duplicate %s" key
  in
  let has key = List.exists (fun a -> a.attr_name.txt = key) attrs in
  let opt key = if has key then [%expr Some [%e get key [%expr ()]]] else [%expr None] in
  let context = match inherited with Some e -> e | None -> [%expr Policy.empty] in
  let context = [%expr Policy.combine [%e context] [%e get "policy" [%expr Policy.empty]]] in
  let context =
    if has "security" then
      [%expr Policy.combine [%e context] (Policy.security [%e get "security" [%expr ()]])]
    else context
  in
  let context =
    if has "pool" then [%expr Policy.combine [%e context] (Policy.pool [%e get "pool" [%expr ()]])]
    else context
  in
  let context =
    [%expr
      Policy.refine ~timeout:[%e opt "timeout"] ~max_input_bytes:[%e opt "max_input_bytes"]
        [%e context]]
  in
  let execution = get "execution" [%expr Immediate] in
  let stream = match execution with [%expr Stream] -> true | _ -> false in
  ( stream,
    Option.is_some inherited || has "policy" || has "security",
    [%expr
      Policy.apply [%e context] [%e opt "exposure"]
        Policy.
          {
            context = Policy.empty;
            exposure = Public;
            execution = [%e execution];
            retries = [%e get "retry" [%expr 0]];
            steps = [%e get "steps" [%expr []]];
            idempotent = [%e get "idempotent" [%expr false]];
            agent = [%e get "agent" [%expr false]];
            approval = [%e get "approval" [%expr false]];
          }] )

let declaration group inherited known graph b =
  let loc = b.pvb_loc in
  let invalid () =
    Location.raise_errorf ~loc
      "Expected let%%universal name : input -> (output, error) result = handler"
  in
  let named = function
    | { ptyp_desc = Ptyp_constr ({ txt = Lident name; _ }, []); _ } -> name
    | _ -> invalid ()
  in
  let stream, inherits, config = policy ~loc inherited b.pvb_attributes in
  let name, input, output, failure, async =
    match (b.pvb_pat.ppat_desc, b.pvb_constraint) with
    | Ppat_var n, Some (Pvc_constraint { typ = [%type: [%t? i] -> [%t? ret]]; _ }) ->
        let o, failure, async =
          match ret with
          | [%type: [%t? o] Workflow.t] when graph -> (o, "string", false)
          | _ when graph -> Location.raise_errorf ~loc "Expected input -> output Workflow.t"
          | [%type: ([%t? o], [%t? e]) result Lwt.t] -> (o, named e, true)
          | [%type: ([%t? o], [%t? e]) result] -> (o, named e, false)
          | _ -> invalid ()
        in
        let item =
          match (stream, o) with
          | true, [%type: [%t? item] Seq.t] -> item
          | true, _ -> Location.raise_errorf ~loc "Stream requires an output Seq.t"
          | false, _ -> o
        in
        (n.txt, named i, named item, failure, async)
    | _ -> invalid ()
  in
  let b, config =
    if not graph then (b, config)
    else (
      if
        List.exists
          (fun a -> List.mem a.attr_name.txt [ "steps"; "execution"; "retry"; "idempotent" ])
          b.pvb_attributes
      then Location.raise_errorf ~loc "Workflow execution is inferred. Declare retries on steps.";
      let body, steps = Ppx_workflow.expand ~loc known b.pvb_expr in
      ( { b with pvb_expr = body },
        [%expr { [%e config] with Policy.execution = Policy.Workflow; steps = [%e steps] }] ))
  in
  let attr key = literal ~loc key b.pvb_attributes in
  let optional key fallback =
    if List.exists (fun a -> a.attr_name.txt = key) b.pvb_attributes then attr key
    else estring ~loc fallback
  in
  let fn n suffix = evar ~loc (n ^ suffix) in
  let schema n = [%expr Ppx_deriving_jsonschema_runtime.json_schema [%e fn n "_jsonschema"]] in
  let handler = if async then evar ~loc name else [%expr Operation.sync [%e evar ~loc name]] in
  let errors, handler =
    if failure = "string" then
      ([%expr []], [%expr Operation.map_error (fun msg -> Domain.Invalid msg) [%e handler]])
    else
      ( [%expr Domain.cases [%e schema failure]],
        [%expr
          Operation.map_error (fun e -> Domain.reject ([%e fn failure "_to_yojson"] e)) [%e handler]]
      )
  in
  let handler = if graph then evar ~loc name else handler in
  let entry =
    [%expr
      [%e
        evar ~loc
          (if graph then "Operation.make_workflow"
           else if stream then "Operation.make_stream"
           else "Operation.make")]
        ~errors:[%e errors] ~policy:[%e config] ~group:[%e optional "group" group]
        ~name:[%e optional "operation_id" name] ~description:[%e attr "description"]
        ~scope:[%e if inherits then optional "scope" "" else attr "scope"]
        ~input:[%e schema input] ~output:[%e schema output] [%e fn input "_of_yojson"]
        [%e fn output "_to_yojson"] [%e handler]]
  in
  let plain =
    {
      b with
      pvb_attributes =
        List.filter
          (fun a ->
            if
              List.mem a.attr_name.txt
                [
                  "description";
                  "policy";
                  "security";
                  "pool";
                  "timeout";
                  "max_input_bytes";
                  "scope";
                  "operation_id";
                  "group";
                  "execution";
                  "exposure";
                  "steps";
                  "idempotent";
                  "retry";
                  "approval";
                  "agent";
                ]
            then false
            else if String.starts_with ~prefix:"ocaml." a.attr_name.txt then true
            else
              Location.raise_errorf ~loc:a.attr_loc "Unknown universal attribute %s" a.attr_name.txt)
          b.pvb_attributes;
    }
  in
  (name, (input, output), [ input; output; failure ], pstr_value ~loc Nonrecursive [ plain ], entry)

let rec collect ~root group parent items =
  let context = ref parent and declared = ref false in
  let known = ref [] in
  let types = ref [] and entries = ref [] and names = ref [] in
  let replace item =
    match item.pstr_desc with
    | Pstr_attribute { attr_name = { txt = "policy"; loc }; attr_payload; _ } ->
        if !declared || !entries <> [] then
          Location.raise_errorf ~loc
            "Declare one policy before the first universal function or module";
        declared := true;
        let e =
          match attr_payload with
          | PStr [ { pstr_desc = Pstr_eval (e, _); _ } ] -> e
          | _ -> Location.raise_errorf ~loc "Expected a policy expression"
        in
        let base = Option.value parent ~default:[%expr Policy.empty] in
        let label = gen_symbol ~prefix:"__uf_context" () in
        context := Some (evar ~loc label);
        [%str let [%p ppat_var ~loc { txt = label; loc }] = Policy.combine [%e base] [%e e]]
    | Pstr_extension
        ( ( { txt = ("universal" | "workflow") as kind; loc },
            PStr [ { pstr_desc = Pstr_value (Nonrecursive, [ b ]); _ } ] ),
          _ ) ->
        let name, signature, records, plain, entry =
          declaration group !context !known (kind = "workflow") b
        in
        if kind = "universal" then known := (name, signature) :: !known;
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
        List.iter
          (fun a ->
            if
              List.mem a.attr_name.txt
                [ "policy"; "pool"; "security"; "scope"; "exposure"; "timeout"; "max_input_bytes" ]
            then
              Location.raise_errorf ~loc:a.attr_loc
                "Place [@@@@@@policy ...] inside the module before its declarations")
          binding.pmb_attributes;
        let body, has_exports, inherited = collect ~root:false name !context body in
        types := inherited @ !types;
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
  if !entries = [] then (items, false, [])
  else
    let () =
      List.iter
        (function
          | { pstr_desc = Pstr_attribute { attr_name = { txt; loc }; _ }; _ }
            when not
                   (String.starts_with ~prefix:"ocaml." txt
                   || List.mem txt [ "warning"; "alert"; "warnerror"; "doc"; "text" ]) ->
              Location.raise_errorf ~loc "Unknown floating attribute %s in function module" txt
          | _ -> ())
        body
    in
    let needed, inherited = Ppx_types.dependencies body !types in
    let decorate = Ppx_types.decorate needed in
    let loc = (List.hd items).pstr_loc in
    let defaults =
      if root then [%str let uf_default = [%e Option.value !context ~default:[%expr Policy.empty]]]
      else []
    in
    ( List.concat_map decorate body @ defaults
      @ [%str let uf_exports = Stdlib.List.concat [%e elist ~loc (List.rev !entries)]],
      true,
      inherited )

let expand items =
  let result, _, _ = collect ~root:true "General" None items in
  result

let () = Driver.register_transformation "uf" ~preprocess_impl:expand
