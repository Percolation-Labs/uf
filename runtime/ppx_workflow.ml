open Ppxlib
open Ast_builder.Default

(* Bind only referenced steps from this lexical scope. OCaml infers every edge. *)
let expand ~loc known body =
  let uses = ref [] in
  let scan =
    object
      inherit Ast_traverse.iter as super

      method! expression e =
        (match e.pexp_desc with
        | Pexp_ident { txt = Lident n; _ } when List.mem_assoc n known ->
            if not (List.mem n !uses) then uses := n :: !uses
        | _ -> ());
        super#expression e
    end
  in
  scan#expression body;
  if !uses = [] then
    Location.raise_errorf ~loc "A workflow needs a previously declared universal step";
  let name n = [%expr [%e evar ~loc ("__uf_" ^ n)].Operation.name] in
  let bind n expr =
    let input, output = List.assoc n known in
    let pat = ppat_var ~loc { txt = n; loc } in
    [%expr
      let [%p pat] =
       fun x ->
        Workflow.task [%e name n]
          [%e evar ~loc (input ^ "_to_yojson")]
          [%e evar ~loc (output ^ "_of_yojson")]
          x
      in
      [%e expr]]
  in
  let value = List.fold_right bind !uses body in
  ( [%expr
      let open! Workflow in
      [%e value]],
    elist ~loc (List.map name !uses) )
