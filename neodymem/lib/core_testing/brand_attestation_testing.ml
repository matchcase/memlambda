(* §17.5: test-only Brand_attestation constructor.  Extracted from
   lib/core/brand_attestation.ml [module For_testing] in M11.7 slice 2. *)

open Neodymem_core

let mint (s : string) : Brand_attestation.t = s
