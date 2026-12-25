(* §8.4 / §22.4: Parse ontology/top.dl S-expressions into [tbox].
   `(disjoint A B)` desugars to `A ⊑ ¬B`. *)

open Dl_types
open Dl_sexp

let err fmt = Printf.ksprintf (fun s -> raise (Dl_error s)) fmt

let rec parse_concept (sx : sexp) : concept =
  match sx with
  | SAtom "Top"    | SAtom "⊤" -> C_top
  | SAtom "Bot"    | SAtom "Bottom" | SAtom "⊥" -> C_bot
  | SAtom name ->
      if name = "" then err "empty concept name";
      C_atom name
  | SList [SAtom "not"; c] -> C_neg (parse_concept c)
  | SList (SAtom "and" :: rest) ->
      (match List.map parse_concept rest with
       | []        -> err "(and) needs at least one operand"
       | [c]       -> c
       | x :: xs   -> List.fold_left (fun acc c -> C_and (acc, c)) x xs)
  | SList (SAtom "or" :: rest) ->
      (match List.map parse_concept rest with
       | []        -> err "(or) needs at least one operand"
       | [c]       -> c
       | x :: xs   -> List.fold_left (fun acc c -> C_or (acc, c)) x xs)
  | SList [SAtom "some"; SAtom r; c] -> C_some (r, parse_concept c)
  | SList [SAtom "all";  SAtom r; c] -> C_all  (r, parse_concept c)
  | SList _ -> err "unrecognized concept expr: %s" (to_string sx)

let parse_decl (sx : sexp) : axiom list =
  match sx with
  | SList [SAtom "subsumes"; sub; sup] ->
      [ (parse_concept sub, parse_concept sup) ]
  | SList [SAtom "disjoint"; a; b] ->
      let ca = parse_concept a in
      let cb = parse_concept b in
      [ (ca, C_neg cb); (cb, C_neg ca) ]
  | _ -> err "unrecognized declaration: %s" (to_string sx)

let parse_tbox (sx : sexp) : tbox =
  match sx with
  | SList (SAtom "tbox" :: decls) ->
      make_tbox (List.concat_map parse_decl decls)
  | _ -> err "expected (tbox ...) at toplevel, got: %s" (to_string sx)

let parse_top_dl (s : string) : tbox =
  match parse_string s with
  | [tbox] -> parse_tbox tbox
  | xs -> err "expected exactly one toplevel form, got %d" (List.length xs)

let parse_axiom_decls (s : string) : axiom list =
  let xs = parse_string s in
  List.concat_map parse_decl xs

(* ABox parser (debug-only at M2; real ABoxes come from M9 extraction).
     (instance <eid> <concept>)
     (role     <eid> <role> <value>)
   <value> := <eid>          - entity-typed role filler
            | "string"       - string literal
            | INT            - int64 literal
            | true | false   - bool literal
*)

let parse_value (sx : sexp) : abox_value =
  match sx with
  | SAtom "true"  -> V_bool true
  | SAtom "false" -> V_bool false
  | SAtom s when String.length s >= 2
                 && s.[0] = '"' && s.[String.length s - 1] = '"' ->
      V_string (String.sub s 1 (String.length s - 2))
  | SAtom s ->
      (try V_int (Int64.of_string s)
       with _ -> V_entity s)   (* default: treat as entity_id *)
  | SList _ -> err "expected scalar value, got: %s" (to_string sx)

let parse_abox_decl (sx : sexp) : (Neodymem_core.Id.entity_id * concept) list
                                * (Neodymem_core.Id.entity_id * role * abox_value) list =
  match sx with
  | SList [SAtom "instance"; SAtom eid; cx] ->
      ([(eid, parse_concept cx)], [])
  | SList [SAtom "role"; SAtom eid; SAtom r; v] ->
      ([], [(eid, r, parse_value v)])
  | _ -> err "unrecognized ABox decl: %s" (to_string sx)

let parse_abox (s : string) : abox =
  let xs = parse_string s in
  let inst_acc = ref [] in
  let rf_acc = ref [] in
  List.iter (fun sx ->
    let is, rs = parse_abox_decl sx in
    inst_acc := is @ !inst_acc;
    rf_acc := rs @ !rf_acc
  ) xs;
  { instances = List.rev !inst_acc; role_facts = List.rev !rf_acc }
