(* §17.5: test-only Atms constructors.  Extracted from
   lib/atms/atms.ml [module For_testing] in M11.7 slice 2b. *)

open Neodymem_atms

let mint_world (t : Atms.t) (s : Atms.assumption_set) : Atms.world_id =
  let wid = t.next_wid in
  t.next_wid <- wid + 1;
  let cid = Atms.cid_of_wid wid in
  let w : Atms.focused_world = {
    wid;
    focus = s;
    kind = `Hypothetical;
    live = true;
    traffic = 0;
    cid;
  } in
  Hashtbl.add t.worlds wid w;
  wid

let mint_assumption_id (n : int) : Atms.assumption_id = n

let force_demote (t : Atms.t) (wid : Atms.world_id) : unit =
  match Hashtbl.find_opt t.worlds wid with
  | Some w when w.kind <> `Real -> w.live <- false
  | _ -> ()

let real_world_id (_t : Atms.t) : Atms.world_id = 0

let emitted_audit_kinds (t : Atms.t) : string list =
  List.rev t.emitted_audit_kinds
