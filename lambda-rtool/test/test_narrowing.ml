(** Tests for refinement narrowing (SPEC §4.5.5).

    T-If-Narrow narrows a binder's refinement in the then/else branches
    of an [if c then ... else ...] expression based on the closed
    predicate grammar P. This commit ships the leaf-form subset:
      P ::= x op k         (Int comparison: ==, !=, <, ≤, >, ≥)
          | x == "lit"     (String enum)
          | x != "lit"

    Boolean connectives ([not], [&&], [||]) and [length(x) op k] are
    deferred to follow-on commits. Until they land, any predicate
    composed of connectives is treated as PUnknown (no narrowing,
    sound default). *)

open Lambda_rtool

let parse_and_check s =
  match Lambda_rtool.parse_string s with
  | Error e -> Error (`Parse e)
  | Ok prog ->
    match Typing.check_program prog with
    | Error errs -> Error (`Type errs)
    | Ok r -> Ok r

let should_typecheck s () =
  match parse_and_check s with
  | Ok _ -> ()
  | Error (`Parse e) -> Alcotest.fail ("Parse: " ^ e)
  | Error (`Type errs) ->
    let msg = String.concat "\n" (List.map Typing.format_error errs) in
    Alcotest.fail ("Type: " ^ msg)

let should_fail_with pred desc s () =
  match parse_and_check s with
  | Error (`Type errs) ->
    if List.exists pred errs then ()
    else
      let msg = String.concat "\n" (List.map Typing.format_error errs) in
      Alcotest.fail ("Expected " ^ desc ^ " but got:\n" ^ msg)
  | Error (`Parse e) -> Alcotest.fail ("Parse: " ^ e)
  | Ok (ty, _) ->
    Alcotest.fail ("Expected " ^ desc ^ " but got: " ^ Syntax.show_ty ty)

let is_refinement_violation = function
  | Typing.RefinementViolation _ -> true | _ -> false

(* === Narrowing into Int<a..a> via [x == k] ===
   In [if x == 5 then expects-5(x) else expects-other(x)],
   the then-branch sees [x : Int<5..5>]. *)

let test_narrow_int_eq_then_branch_admits_singleton () =
  should_typecheck {|
    let consume_5 = fn n: Int<5..5> => n in
    fn x: Int =>
      if x == 5 then consume_5 x else 0
  |} ()

(* The else-branch of [x == 5] does NOT statically narrow to "x ≠ 5"
   (the complement of a singleton range isn't representable as a single
   range). So [consume_5 x] in the else-branch must NOT typecheck:
   the else-refinement falls back to the original phi (Int<-∞..∞>). *)
let test_narrow_int_eq_else_branch_unrefined_for_complement () =
  (* The else-branch sees x at its original Int<-∞..∞>, so it cannot
     be coerced to Int<5..5>. *)
  should_fail_with is_refinement_violation
    "RefinementViolation (Int into Int<5..5> in else-branch)"
    {|
      let consume_5 = fn n: Int<5..5> => n in
      fn x: Int =>
        if x == 5 then 0 else consume_5 x
    |} ()

(* === Narrowing via [x < k] ===
   Then-branch: x < k → Int<-∞..k-1>. Else-branch: x ≥ k → Int<k..∞>. *)

let test_narrow_int_lt_then_branch () =
  should_typecheck {|
    let consume_neg = fn n: Int<..-1> => n in
    fn x: Int =>
      if x < 0 then consume_neg x else 0
  |} ()

let test_narrow_int_lt_else_branch () =
  should_typecheck {|
    let consume_nonneg = fn n: Int<0..> => n in
    fn x: Int =>
      if x < 0 then 0 else consume_nonneg x
  |} ()

let test_narrow_int_lt_then_does_not_admit_complement () =
  should_fail_with is_refinement_violation
    "RefinementViolation (then-branch x<0 cannot satisfy Int<0..>)"
    {|
      let consume_nonneg = fn n: Int<0..> => n in
      fn x: Int =>
        if x < 0 then consume_nonneg x else 0
    |} ()

(* === Narrowing via [x ≤ k], [x > k], [x ≥ k] === *)

let test_narrow_int_le_then_branch () =
  should_typecheck {|
    let consume = fn n: Int<..10> => n in
    fn x: Int =>
      if x <= 10 then consume x else 0
  |} ()

let test_narrow_int_gt_then_branch () =
  should_typecheck {|
    let consume = fn n: Int<11..> => n in
    fn x: Int =>
      if x > 10 then consume x else 0
  |} ()

let test_narrow_int_ge_then_branch () =
  should_typecheck {|
    let consume = fn n: Int<10..> => n in
    fn x: Int =>
      if x >= 10 then consume x else 0
  |} ()

(* === Narrowing via [x != k] ===
   Symmetric to [x == k]: then-branch is the complement (unrefined),
   else-branch is the singleton. *)

let test_narrow_int_neq_else_branch () =
  should_typecheck {|
    let consume_5 = fn n: Int<5..5> => n in
    fn x: Int =>
      if x != 5 then 0 else consume_5 x
  |} ()

(* === Narrowing String enums via [x == "lit"] ===
   The then-branch narrows to the singleton enum; the else-branch
   removes the literal from the enum. *)

let test_narrow_str_eq_then_singleton () =
  should_typecheck {|
    let consume = fn s: String<{"OPEN"}> => s in
    fn x: String<{"OPEN", "CLOSED"}> =>
      if x == "OPEN" then consume x else "fallback"
  |} ()

let test_narrow_str_eq_else_complement () =
  (* Else-branch of [x == "OPEN"] in [x: {"OPEN","CLOSED"}] narrows
     to {"CLOSED"}. *)
  should_typecheck {|
    let consume = fn s: String<{"CLOSED"}> => s in
    fn x: String<{"OPEN", "CLOSED"}> =>
      if x == "OPEN" then "fallback" else consume x
  |} ()

let test_narrow_str_eq_else_complement_three_way () =
  (* {"A","B","C"} with [x == "A"]: else-branch is {"B","C"}. *)
  should_typecheck {|
    let consume = fn s: String<{"B", "C"}> => s in
    fn x: String<{"A", "B", "C"}> =>
      if x == "A" then "fallback" else consume x
  |} ()

let test_narrow_str_eq_then_does_not_admit_complement () =
  should_fail_with is_refinement_violation
    "RefinementViolation (then-branch x==\"OPEN\" cannot satisfy {\"CLOSED\"})"
    {|
      let consume = fn s: String<{"CLOSED"}> => s in
      fn x: String<{"OPEN", "CLOSED"}> =>
        if x == "OPEN" then consume x else "fallback"
    |} ()

(* === Narrowing String enums via [x != "lit"] ===
   Symmetric to [x == "lit"]. *)

let test_narrow_str_neq_then_complement () =
  should_typecheck {|
    let consume = fn s: String<{"CLOSED"}> => s in
    fn x: String<{"OPEN", "CLOSED"}> =>
      if x != "OPEN" then consume x else "fallback"
  |} ()

(* === Predicates outside the closed grammar: no narrowing === *)

let test_unknown_predicate_no_narrowing () =
  (* [x + 1 == 5] is not in the closed grammar; no narrowing. The
     then-branch sees x at its original type. *)
  should_fail_with is_refinement_violation
    "RefinementViolation (no narrowing for x+1==5)"
    {|
      let consume_5 = fn n: Int<5..5> => n in
      fn x: Int =>
        if (x + 1) == 5 then consume_5 x else 0
    |} ()

(* === Narrowing only the recognized binder; other binders unchanged === *)

let test_narrow_only_named_binder () =
  (* In [if x == 5 then ... else ...], only x is narrowed.
     A separate binder y in scope is unaffected. *)
  should_typecheck {|
    let consume_5 = fn n: Int<5..5> => n in
    fn x: Int =>
      fn y: Int =>
        if x == 5 then consume_5 x else y
  |} ()

(* === Boolean connectives (SPEC §4.5.5) ===
       narrow(P1 && P2, x:phi) = (phi_t1' ⊓ phi_t2',  phi ⊓ (phi_e1' ⊔ phi_e2'))
       narrow(P1 || P2, x:phi) = (phi ⊓ (phi_t1' ⊔ phi_t2'),  phi_e1' ⊓ phi_e2')
       Pass 1: x-irrelevant subterms fold to (phi, phi). *)

(* AND on a single binder: x > 5 && x < 10 narrows then-branch to
   intersection Int<6..9>. *)
let test_narrow_and_same_binder_then () =
  should_typecheck {|
    let consume = fn n: Int<6..9> => n in
    fn x: Int =>
      if x > 5 && x < 10 then consume x else 0
  |} ()

(* AND then-branch: cannot satisfy refinements outside the intersection. *)
let test_narrow_and_same_binder_then_rejects_outside () =
  should_fail_with is_refinement_violation
    "RefinementViolation (then x>5 && x<10 cannot satisfy Int<11..>)"
    {|
      let consume = fn n: Int<11..> => n in
      fn x: Int =>
        if x > 5 && x < 10 then consume x else 0
    |} ()

(* OR on a single binder: x == 1 || x == 2 narrows then-branch to
   the join {1} ⊔ {2} of singleton ranges, clamped to phi. The
   meet/join of two singleton ranges in Range kind is the convex
   hull Int<1..2>. *)
let test_narrow_or_same_binder_then () =
  should_typecheck {|
    let consume = fn n: Int<1..2> => n in
    fn x: Int =>
      if x == 1 || x == 2 then consume x else 0
  |} ()

(* OR else-branch: !(x==1) && !(x==2); both singletons excluded.
   The else combinator is meet of (top, top) clamped... wait, actually
   for x == k the else-refinement falls to top (we cannot
   single-range-express the complement). So OR-else is meet of
   (top, top) = top, no information. We test that the else-branch
   typechecks at unconstrained Int. *)
let test_narrow_or_same_binder_else_no_info () =
  (* Else-branch sees x at unconstrained Int (cannot satisfy Int<1..2>,
     and matches the Int branch without overflowing arithmetic). *)
  should_typecheck {|
    fn x: Int =>
      if x == 1 || x == 2 then 0 else x
  |} ()

(* AND with x-irrelevant subterm: the irrelevant subterm folds to
   (phi, phi), so narrowing is determined by the relevant subterm
   alone. (x > 5) && (y > 0) narrows x exactly as (x > 5). *)
let test_narrow_and_irrelevant_subterm_for_x () =
  should_typecheck {|
    let consume = fn n: Int<6..> => n in
    fn x: Int =>
      fn y: Int =>
        if x > 5 && y > 0 then consume x else 0
  |} ()

(* Multi-binder simultaneous narrow: x narrows on its leaf, y on its
   leaf, both visible in the then-branch. *)
let test_narrow_and_two_binders_simultaneous () =
  should_typecheck {|
    let cx = fn n: Int<6..> => n in
    let cy = fn n: Int<11..> => n in
    fn x: Int =>
      fn y: Int =>
        if x > 5 && y > 10 then
          let _ = cx x in cy y
        else 0
  |} ()

(* OR with x-relevant + x-irrelevant subterm: irrelevant folds to
   (phi, phi), so the relevant branch is joined with phi, yielding
   phi (no narrowing in the then-branch, because the disjunction may
   be true via the irrelevant clause).
   Per SPEC §4.5.5 line 540-546 worked example. *)
let test_narrow_or_irrelevant_loses_then_info () =
  (* x : Int<0..10>, predicate is (x == 5) || (y > 0).
     For x: P2' = (phi_x, phi_x). Then narrow(P1||P2', x) =
       (phi_x ⊓ ({5} ⊔ phi_x), {5}-complement-top ⊓ phi_x)
     = (phi_x, phi_x).  (then-branch unrefined.)
     The expected behavior: a consumer of Int<5..5> in the
     then-branch is REJECTED. *)
  should_fail_with is_refinement_violation
    "RefinementViolation (OR with irrelevant subterm loses then-narrow)"
    {|
      let consume = fn n: Int<5..5> => n in
      fn x: Int<0..10> =>
        fn y: Int =>
          if x == 5 || y > 0 then consume x else 0
    |} ()

(* Nested mixed-relevance regression from THEORY_FIXES L1. The outer
   disjunction is false for x = CLOSED, y = 0, so that reachable value must
   survive the inferred else refinement. *)
let test_narrow_nested_mixed_relevance_else_contains_closed () =
  should_typecheck {|
    let consume = fn s: String<{"CLOSED"}> => s in
    fn x: String<{"OPEN", "CLOSED"}> =>
      fn y: Int =>
        if x == "OPEN" || (x == "CLOSED" && y > 0) then
          "ok"
        else
          consume x
  |} ()

(* The same reachable else branch must not be treated as bottom: bottom would
   be a subtype of OPEN and make this deliberately invalid consumer pass. *)
let test_narrow_nested_mixed_relevance_else_rejects_open () =
  should_fail_with is_refinement_violation
    "RefinementViolation (reachable CLOSED else branch cannot satisfy OPEN)"
    {|
      let consume = fn s: String<{"OPEN"}> => s in
      fn x: String<{"OPEN", "CLOSED"}> =>
        fn y: Int =>
          if x == "OPEN" || (x == "CLOSED" && y > 0) then
            "ok"
          else
            consume x
    |} ()

(* === Round-12 P0 regression: range_gt / range_ge with NegInf upper bound
       silently produced canonical bottom range, which is a subtype of
       any refinement. This made narrowing a soundness break: a
       then-branch x>k typechecked at any expected refinement. Each
       check below pins a NEGATIVE case where the narrowed refinement
       must NOT be a subtype of the expected refinement. === *)

let test_round12_p0_x_gt_k_does_not_admit_negative () =
  (* x > 10 then-branch should narrow to Int<11..>, NOT bot. So a
     consumer expecting Int<..-1> must REJECT it. *)
  should_fail_with is_refinement_violation
    "RefinementViolation (then-branch x>10 cannot satisfy Int<..-1>)"
    {|
      let consume_neg = fn n: Int<..-1> => n in
      fn x: Int =>
        if x > 10 then consume_neg x else 0
    |} ()

let test_round12_p0_x_ge_k_does_not_admit_zero_only () =
  should_fail_with is_refinement_violation
    "RefinementViolation (then-branch x>=100 cannot satisfy Int<0..0>)"
    {|
      let consume_zero = fn n: Int<0..0> => n in
      fn x: Int =>
        if x >= 100 then consume_zero x else 0
    |} ()

let test_round12_p0_x_le_k_else_does_not_admit_universe () =
  (* x <= k else-branch should narrow to Int<k+1..>. Verify the
     symmetric case that x ≤ 10 else-branch admits Int<11..> but NOT
     Int<..-1>. *)
  should_fail_with is_refinement_violation
    "RefinementViolation (else-branch x<=10 cannot satisfy Int<..-1>)"
    {|
      let consume_neg = fn n: Int<..-1> => n in
      fn x: Int =>
        if x <= 10 then 0 else consume_neg x
    |} ()

let test_round12_p0_x_lt_k_else_does_not_admit_strictly_neg () =
  should_fail_with is_refinement_violation
    "RefinementViolation (else-branch x<10 cannot satisfy Int<..-1>)"
    {|
      let consume_neg = fn n: Int<..-1> => n in
      fn x: Int =>
        if x < 10 then 0 else consume_neg x
    |} ()

(* Sanity: the same x>=100 else-branch SHOULD admit Int<..99>. *)
let test_round12_p0_x_ge_k_else_admits_below () =
  should_typecheck {|
    let consume = fn n: Int<..99> => n in
    fn x: Int =>
      if x >= 100 then 0 else consume x
  |} ()

(* === Pre-existing refinement: meet preserves narrowing === *)

let test_narrow_preserves_existing_refinement () =
  (* x : Int<0..10> with [x == 5] narrows then-branch to
     Int<0..10> ⊓ Int<5..5> = Int<5..5>. *)
  should_typecheck {|
    let consume_5 = fn n: Int<5..5> => n in
    fn x: Int<0..10> =>
      if x == 5 then consume_5 x else 0
  |} ()

(* Linear-binder narrowing is delicate: [base_of_ty_for_narrow] now
   peels [TLinear] so the dispatch recognizes the inner Int. But the
   surrounding linearity check ([count_linear_uses]) counts predicate
   uses (e.g. [x > 4]) as consumption, which forbids subsequent use of
   the binder in branches. SPEC §4.5.5 line 493 says narrowing is
   non-consuming; fixing the linearity counter to skip predicate uses
   is out of scope for this round; punted to a follow-on commit. *)

(* === Test suite === *)

let () =
  Alcotest.run "narrowing" [
    "int-eq", [
      "then-branch-singleton", `Quick,
        test_narrow_int_eq_then_branch_admits_singleton;
      "else-branch-unrefined", `Quick,
        test_narrow_int_eq_else_branch_unrefined_for_complement;
    ];
    "int-comparison", [
      "lt-then", `Quick, test_narrow_int_lt_then_branch;
      "lt-else", `Quick, test_narrow_int_lt_else_branch;
      "lt-then-no-complement", `Quick,
        test_narrow_int_lt_then_does_not_admit_complement;
      "le-then", `Quick, test_narrow_int_le_then_branch;
      "gt-then", `Quick, test_narrow_int_gt_then_branch;
      "ge-then", `Quick, test_narrow_int_ge_then_branch;
      "neq-else-singleton", `Quick, test_narrow_int_neq_else_branch;
    ];
    "str-eq", [
      "then-singleton", `Quick, test_narrow_str_eq_then_singleton;
      "else-complement", `Quick, test_narrow_str_eq_else_complement;
      "else-complement-three-way", `Quick,
        test_narrow_str_eq_else_complement_three_way;
      "then-no-complement", `Quick,
        test_narrow_str_eq_then_does_not_admit_complement;
    ];
    "str-neq", [
      "then-complement", `Quick, test_narrow_str_neq_then_complement;
    ];
    "unknown-predicate", [
      "no-narrowing-arithmetic", `Quick,
        test_unknown_predicate_no_narrowing;
    ];
    "scope", [
      "only-named-binder", `Quick, test_narrow_only_named_binder;
      "preserves-existing-refinement", `Quick,
        test_narrow_preserves_existing_refinement;
    ];
    "connectives", [
      "and-same-binder-then", `Quick, test_narrow_and_same_binder_then;
      "and-same-binder-then-rejects-outside", `Quick,
        test_narrow_and_same_binder_then_rejects_outside;
      "or-same-binder-then", `Quick, test_narrow_or_same_binder_then;
      "or-same-binder-else-no-info", `Quick,
        test_narrow_or_same_binder_else_no_info;
      "and-irrelevant-subterm", `Quick,
        test_narrow_and_irrelevant_subterm_for_x;
      "and-two-binders-simultaneous", `Quick,
        test_narrow_and_two_binders_simultaneous;
      "or-irrelevant-loses-then-info", `Quick,
        test_narrow_or_irrelevant_loses_then_info;
      "nested-mixed-relevance-else", `Quick,
        test_narrow_nested_mixed_relevance_else_contains_closed;
      "nested-mixed-relevance-else-rejects-open", `Quick,
        test_narrow_nested_mixed_relevance_else_rejects_open;
    ];
    "length-narrowing", [
      (* SPEC §4.5.5 leaf form [length(x) op k] narrows the binder's
         [<len R>] component instead of its top-level Range. *)
      "length(s) > 0 narrows String to len 1..", `Quick, (fun () ->
        should_typecheck {|
          let consume = fn s: String<len 1..> => s in
          fn s: String =>
            if length(s) > 0 then consume s else ""
        |} ());
      "length(s) <= 64 narrows String to len ..64", `Quick, (fun () ->
        should_typecheck {|
          let consume = fn s: String<len ..64> => s in
          fn s: String =>
            if length(s) <= 64 then consume s else ""
        |} ());
      "length(s) == 5 narrows String to len 5..5", `Quick, (fun () ->
        should_typecheck {|
          let consume = fn s: String<len 5..5> => s in
          fn s: String =>
            if length(s) == 5 then consume s else ""
        |} ());
      "length(xs) > 0 narrows List to len 1..", `Quick, (fun () ->
        (* Simpler else-branch to avoid the if's join-of-branches
           rejecting an empty list against [len 1..]. *)
        should_typecheck {|
          let consume = fn xs: List<len 1.., Int> => xs in
          fn xs: List Int =>
            if length(xs) > 0 then consume xs else xs
        |} ());
      "length(s) op k rejects too-narrow constraint", `Quick, (fun () ->
        (* Then-branch sees s : String<len 1..>, NOT String<len 5..>. *)
        should_fail_with is_refinement_violation
          "RefinementViolation (then s with len 1.. cannot satisfy len 5..)"
          {|
            let consume = fn s: String<len 5..> => s in
            fn s: String =>
              if length(s) > 0 then consume s else ""
          |} ());
      "length narrowing else-branch", `Quick, (fun () ->
        should_typecheck {|
          let consume_short = fn s: String<len ..0> => s in
          fn s: String =>
            if length(s) > 0 then "" else consume_short s
        |} ());
    ];
    "linear-binder-narrowing", [
      (* SPEC §4.5.5 line 493: narrowing on a linear binder is non-consuming
         (it reads the binder, doesn't fire a use). The reconstruction must
         produce [!Int<r>], not [TRefined (TLinear (TRefined (TInt, _)), r)]
         which is a structurally invalid form that the linear-use accountant
         doesn't recognise. Round-1 self-review fix.

         Linear-use accounting requires both branches to consume the binder
         the same number of times, so we use [x] in both arms. *)
      "linear int narrows correctly into !Int<lt-k>", `Quick, (fun () ->
        should_typecheck {|
          let consume_neg = fn n: !Int<..-1> => n in
          let consume_any = fn n: !Int => n in
          fn x: !Int =>
            if x < 0 then consume_neg x else consume_any x
        |} ());
      "linear int narrows correctly into !Int<eq-k>", `Quick, (fun () ->
        should_typecheck {|
          let consume_5 = fn n: !Int<5..5> => n in
          let consume_any = fn n: !Int => n in
          fn x: !Int =>
            if x == 5 then consume_5 x else consume_any x
        |} ());
      "linear narrowing else-branch falls back to phi", `Quick, (fun () ->
        (* The else-branch of [x == 5] doesn't statically narrow to "x ≠ 5",
           so the binder type stays at its pre-narrow shape. We test that
           else-branch consumption succeeds; this requires the linear
           marker to survive the narrow. *)
        should_typecheck {|
          let consume_any = fn n: !Int => n in
          fn x: !Int =>
            if x == 5 then consume_any x else consume_any x
        |} ());
    ];
    "round-12-p0-soundness", [
      "x_gt_k-then-rejects-negative", `Quick,
        test_round12_p0_x_gt_k_does_not_admit_negative;
      "x_ge_k-then-rejects-zero-only", `Quick,
        test_round12_p0_x_ge_k_does_not_admit_zero_only;
      "x_le_k-else-rejects-negative", `Quick,
        test_round12_p0_x_le_k_else_does_not_admit_universe;
      "x_lt_k-else-rejects-strictly-neg", `Quick,
        test_round12_p0_x_lt_k_else_does_not_admit_strictly_neg;
      "x_ge_k-else-admits-below-100", `Quick,
        test_round12_p0_x_ge_k_else_admits_below;
    ];
  ]
