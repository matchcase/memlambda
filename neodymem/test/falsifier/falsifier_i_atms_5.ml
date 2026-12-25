(* I-ATMS-5 falsifier (NEODYMEM.md:1765, §7.4).

   Adversarial probe: record a nogood {a, b} via [Atms_nogood.record];
   verify [Atms_nogood.is_inconsistent] reports any *superset* of
   {a, b} as inconsistent (the spec's "live label contains an inner
   set ⊇ s" reduction); verify it does NOT report a *non-superset* as
   inconsistent.

   The substantive failure mode: a hash-equality false-positive that
   silently passes the inconsistency check (would corrupt
   [would_conflict_on_commit]); covered separately by I-ATMS-5-COLL.
   I-ATMS-5 here is the basic soundness probe.

   Detection signal: is_inconsistent disagrees with the subset/superset
   ground truth on a hand-built case. *)

open Neodymem_core
open Neodymem_atms

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let reg = Atms_nogood.create () in
    let aid_a = 100 and aid_b = 101 and aid_c = 102 and aid_d = 103 in
    let ng : Atms_nogood.t = {
      assumptions = Assumption_set.of_list [aid_a; aid_b];
      reason = Atms_nogood.External_constraint Atms_nogood.EC_user_constraint;
      at = Time.now ();
    } in
    Atms_nogood.record reg ng;

    (* Exact match: must be inconsistent. *)
    let s_exact = Assumption_set.of_list [aid_a; aid_b] in
    if not (Atms_nogood.is_inconsistent reg s_exact) then
      Alcotest.fail
        "I-ATMS-5 violated: is_inconsistent={false} on exact-match recorded nogood";

    (* Superset {a, b, c}: must be inconsistent. *)
    let s_super = Assumption_set.of_list [aid_a; aid_b; aid_c] in
    if not (Atms_nogood.is_inconsistent reg s_super) then
      Alcotest.fail
        "I-ATMS-5 violated: is_inconsistent={false} on superset of recorded nogood";

    (* Superset {a, b, c, d}: must be inconsistent. *)
    let s_super2 = Assumption_set.of_list [aid_a; aid_b; aid_c; aid_d] in
    if not (Atms_nogood.is_inconsistent reg s_super2) then
      Alcotest.fail
        "I-ATMS-5 violated: is_inconsistent={false} on larger superset";

    (* Non-superset {a}: must NOT be inconsistent (only one of the
       two recorded aids present). *)
    let s_partial = Assumption_set.of_list [aid_a] in
    if Atms_nogood.is_inconsistent reg s_partial then
      Alcotest.fail
        "I-ATMS-5 violated: is_inconsistent={true} on partial set (only aid_a)";

    (* Non-superset {b}: must NOT be inconsistent. *)
    let s_partial2 = Assumption_set.of_list [aid_b] in
    if Atms_nogood.is_inconsistent reg s_partial2 then
      Alcotest.fail
        "I-ATMS-5 violated: is_inconsistent={true} on partial set (only aid_b)";

    (* Disjoint set {c, d}: must NOT be inconsistent. *)
    let s_disjoint = Assumption_set.of_list [aid_c; aid_d] in
    if Atms_nogood.is_inconsistent reg s_disjoint then
      Alcotest.fail
        "I-ATMS-5 violated: is_inconsistent={true} on disjoint set";

    (* Empty set: must NOT be inconsistent (degenerate case; empty
       set contains no recorded nogood). *)
    let s_empty = Assumption_set.empty in
    if Atms_nogood.is_inconsistent reg s_empty then
      Alcotest.fail
        "I-ATMS-5 violated: is_inconsistent={true} on empty set")
