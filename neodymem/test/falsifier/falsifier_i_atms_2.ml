(* I-ATMS-2 falsifier (NEODYMEM.md:1750, §7.2).

   Adversarial probe: install a label whose inner sets are NOT
   minimal under the spec's "no proper subset of one inner set
   appears as another inner set in L(b)" rule.  E.g.:

     L(b) = [{a}, {a, b}, {a, b, c}]

   Per §7.2 the canonicalizer keeps only the smallest, dropping
   {a, b} and {a, b, c} as supersets of {a}.  After [set_label] the
   stored label must contain only [{a}].

   The deeper invariant pins minimality *post-cap*: an INNER_SET_CAP
   pruning could leave one inner set whose proper subset has been
   evicted; the canonicalizer's order-of-operations is "minimize
   first, then cap".  This falsifier exercises minimization on a
   small input where the cap is irrelevant.

   Detection signal: post-set_label, the stored label contains a
   non-minimal inner set (i.e., one whose proper subset is also
   present). *)

open Neodymem_core
open Neodymem_atms

let label_str (l : Atms.label) : string =
  let inner s =
    "{" ^ String.concat ","
            (List.map string_of_int (Assumption_set.to_list s)) ^ "}"
  in
  "[" ^ String.concat "," (List.map inner l) ^ "]"

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    let t = Atms.create () in
    let a = 1 and b = 2 and c = 3 in
    let bid : Id.belief_id = "bid_falsifier_atms2" in
    let raw : Atms.label = [
      Assumption_set.of_list [a];
      Assumption_set.of_list [a; b];
      Assumption_set.of_list [a; b; c];
    ] in
    Atms.set_label t bid raw;
    let stored =
      try Hashtbl.find t.belief_label bid
      with Not_found -> Alcotest.fail "set_label produced no entry"
    in
    (* Verify: no inner set in [stored] has a proper subset also in [stored]. *)
    let stored_a = Array.of_list stored in
    let n = Array.length stored_a in
    for i = 0 to n - 1 do
      for j = 0 to n - 1 do
        if i <> j then begin
          let s_i = stored_a.(i) and s_j = stored_a.(j) in
          if Assumption_set.subset s_i s_j
             && not (Assumption_set.equal s_i s_j) then
            Alcotest.failf
              "I-ATMS-2 violated: stored label %s contains non-minimal \
               inner set: %s ⊋ %s"
              (label_str stored)
              (Printf.sprintf "{%s}"
                 (String.concat ","
                    (List.map string_of_int (Assumption_set.to_list s_j))))
              (Printf.sprintf "{%s}"
                 (String.concat ","
                    (List.map string_of_int (Assumption_set.to_list s_i))))
        end
      done
    done)
