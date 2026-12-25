(* §17.5: test-only Defaults constructors.  Extracted from
   lib/defaults/defaults.ml [module For_testing] in M11.7 slice 2b.

   Origin discrimination is load-bearing for I-DEF-3 / I-DEF-5
   falsifiers: the three constructors must produce *distinguishable*
   defs so the falsifier framework can exercise distinct adversarial
   paths.

   - [`Genuine]: well-formed default; passes [register] and (M9+) the
     query evaluator without complaint.
   - [`Adversarial_dup_id]: pins [def_id = "DUPLICATE"] regardless of
     caller-supplied [def_id], so two such mints registered against
     the same registry collide and exercise the duplicate-id reject
     path.  Caller-supplied [def_id] becomes the [name] suffix so the
     two mints are still readable in test output.
   - [`Adversarial_no_prereq]: synthesizes a tautologically-false
     prereq which makes the M9+ query evaluator fail fast; M5's
     permissive [active_for] still returns this default but [fire]
     called via [force_fire] still works for transactionality testing. *)

open Neodymem_ec
open Neodymem_defaults

let mint_def_with_origin ~def_id ~name ~origin : Defaults.def =
  let trivial_pat : Fluent_pattern.t =
    { predicate = "_"; args = [] }
  in
  let collision_id = "DUPLICATE" in
  let bad_pat : Fluent_pattern.t =
    { predicate = ""; args = [] }
  in
  let prereq, def_id, name =
    match origin with
    | `Genuine ->
        (Defaults.Q_holds trivial_pat, def_id, name)
    | `Adversarial_dup_id ->
        (Defaults.Q_holds trivial_pat,
         collision_id,
         Printf.sprintf "%s/dup-of:%s" name def_id)
    | `Adversarial_no_prereq ->
        (Defaults.Q_neg (Defaults.Q_holds bad_pat), def_id, name)
  in
  {
    def_id;
    name;
    prereq;
    justification = Defaults.Q_holds trivial_pat;
    consequent = {
      fluent = trivial_pat;
      kind   = Defaults.K_init;
      value  = None;
    };
    scope      = Defaults.S_global;
    parameters = [];
  }

(* Bypasses [active_for] gating; used by I-DEF-3 / I-DEF-5 falsifier
   tests.  M5 [active_for] is permissive (no query evaluator) so this
   is equivalent to plain [fire] today; kept on the testing surface
   so the M9+ promotion of [active_for] to a real evaluator does not
   break test code. *)
let force_fire = Defaults.fire
