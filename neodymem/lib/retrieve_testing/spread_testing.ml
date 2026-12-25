(* §17.5: test-only Spread accessor.  Extracted from
   lib/retrieve/spread.ml [module For_testing] in M11.7 slice 2b.

   I-RET-2 falsifier needs the visited count, which is internal to
   [activate].  Production callers use the simpler [activate] surface. *)

open Neodymem_retrieve

let activate_with_stats = Spread.activate_internal
