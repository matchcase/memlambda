(* §17.5: test-only Neo_d constructors.  Extracted from
   lib/core/neo_d.ml [module For_testing] in M11.7 slice 2. *)

open Neodymem_core

let mint_unattested_branded_value ~kind ~brand ~payload : Neo_d.value =
  let r = { Refinement.top with brand = Some brand } in
  match kind with
  | `V_id     -> Neo_d.v_id_with_refinements ~eid:payload ~refinements:r
  | `V_string -> Neo_d.v_string_with_refinements ~s:payload ~refinements:r
  | `V_int    ->
      let i = try Int64.of_string payload with _ -> 0L in
      Neo_d.v_int_with_refinements ~i ~refinements:r
  | `V_list   -> Neo_d.v_list_with_refinements ~items:[] ~refinements:r

let mint_final_sink_no_lineage ~payload : Neo_d.value =
  let r =
    { Refinement.top with
      sink = Some { Refinement.sink_kind = "SQL"; position = "Final" };
      taint_lineage = Refinement.TL_untrusted }
  in
  Neo_d.v_string_with_refinements ~s:payload ~refinements:r
