(* §17.5: test-only Context constructors.  Extracted from
   lib/hypo/context.ml [module For_testing] in M11.7 slice 2b. *)

open Neodymem_hypo

(* Bypasses production [fork_hypothetical] / [of_serializable].  The
   I-CTX-1 falsifier asserts the live engine rejects circularity at
   first traversal; this constructor lets falsifiers build adversarial
   inputs. *)
let mint_circular_parent ~cid ~parent : Context.t =
  {
    cid;
    kind   = Hypothetical;
    parent = Some parent;
    focus  = Neodymem_atms.Assumption_set.empty;
    label_filter = (fun _ -> false);
  }

let mint_with_kind_mismatch ~cid ~declared_kind ~brand_str : Context.t =
  let _ = brand_str in
  {
    cid;
    kind   = declared_kind;
    parent = None;
    focus  = Neodymem_atms.Assumption_set.empty;
    label_filter = (fun _ -> false);
  }
