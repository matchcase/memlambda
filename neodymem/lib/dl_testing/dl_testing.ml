(* §17.5: test-only Dl helper.  Extracted from lib/dl/dl.ml
   [module For_testing] in M11.7 slice 2b. *)

open Neodymem_dl

let subsumes_uncached ~(tbox : Dl.tbox) ~sub ~sup : bool =
  Dl_tableau.subsumes ~tbox:tbox.axioms ~sub ~sup
