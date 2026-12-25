(* §10.2: internal AMR representation, factored out so that both
   [Extract] (the normalizer) and [Amr_driver] (the sidecar wire
   adapter) can name the same record type without a cycle.

   Penman/AMR is rendered as a recursive tree with a concept root and
   labeled-arc children.  We keep this minimal: parsed [amr_node]s
   feed the deterministic normalizer in [Extract.amr_to_event_or_
   fluent].  AMR re-entrancies are represented as [AA_var_ref] (back-
   reference to a previously-named variable); entity resolution
   rewrites them to entity_id refs after [Entity.resolve_in_value]. *)

type amr_node = {
  variable : string;            (* "x1", "x2"; anonymous referent *)
  concept  : string;            (* PropBank-style: "buy-01", "person", "love-NN" *)
  args     : (string * amr_arg) list;
}
and amr_arg =
  | AA_node    of amr_node
  | AA_string  of string
  | AA_int     of int64
  | AA_var_ref of string        (* re-entrancy: refers back to a previously-named variable *)
