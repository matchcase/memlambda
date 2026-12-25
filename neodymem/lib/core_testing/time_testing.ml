(* §17.5 / I-TIME-2: test-only mint with duplicate rejection.
   Extracted from lib/core/time.ml [module For_testing] in M11.7 slice 2.
   This library is excluded from release builds via the
   tool/check_release_link.sh CI gate. *)

open Neodymem_core

exception Test_collision

let issued : (int64 * int, unit) Hashtbl.t = Hashtbl.create 256

let mint ~ns ~seq : Time.t =
  if Hashtbl.mem issued (ns, seq) then raise Test_collision;
  Hashtbl.add issued (ns, seq) ();
  { Time.ns; seq }

let reset_for_test () = Hashtbl.clear issued
