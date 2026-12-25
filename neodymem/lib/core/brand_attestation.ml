(* §4.3: Brand_attestation.  The engineering shape of T7 (Brand
   Disjointness): a brand on a predicate symbol or value can only
   originate from an authorized minting site.

   Per-brand mint functions enforce site discipline (CI grep allowlist
   per `tool/check_brand_mint_sites.sh`).  Wire re-attestation via
   [from_wire] is the only way a brand string from a deserialization
   boundary becomes a [t]. *)

type t = string [@@deriving bin_io, sexp]
(* the brand name; will be made [private] at the .mli boundary in
   a later milestone.  Bin_prot encoding is the underlying string;
   production deserializers MUST re-attest via [Internal.from_wire]
   per I-BRAND-3 (§14.4). *)

let to_string s = s

(* Closed allowlist of v1 brand names that the engine's [from_wire]
   path will re-attest.  Entity-class brands are queried at runtime via
   [Entity.is_known_brand]; the M0 skeleton hardcodes the structural
   subset here. *)
let v1_closed_brand_names = [ "RegisteredTool"; "RealContext"; "HypotheticalContext" ]

module Internal = struct
  type wire_origin =
    | WO_replay   of { offset: int64 }
    | WO_rpc      of { method_name: string; conn_id: string }
    | WO_snapshot of { snapshot_id: string; signature_verified: bool }

  (* Per-brand mint functions.  Each is callable only from one engine
     module per the CI allowlist; runtime check is grep-based, not
     type-system enforced. *)

  let mint_registered_tool (_sid : Id.skill_id) : t = "RegisteredTool"

  (* §11.2: entity-class brands.  Each entity carries its own
     λ-RTool brand string.  M9 wires the actual brand → [t] mapping
     through the Entity module: [mint_entity_class] takes the
     entity's stored brand and returns it as an attestation; the
     caller (Entity.mint or Entity.resolve) is the CI-allowlisted
     site.  Pre-M9 this was a placeholder; the M9 caller passes the
     real brand string. *)
  let mint_entity_class ~brand (_eid : Id.entity_id) : t = brand

  let mint_real_context () : t = "RealContext"
  let mint_hypothetical_context (_cid : Id.context_id) : t = "HypotheticalContext"

  (* Cross-layer hook for [Entity.is_known_brand].  Entity is a
     downstream library; [Brand_attestation] cannot depend on it
     directly without a cycle.  The hook is set at boot
     (lib/api or test setup) and consulted on every [from_wire]
     call against unknown closed-set brands.

     [entity_brand_check_installed] tracks whether boot-time wiring
     ran.  When [from_wire] sees a brand outside the closed allowlist
     and the hook is not installed, it returns [`Hook_not_installed]
     instead of [`Unknown_brand] so the caller can distinguish a
     deployer misconfiguration from a true unknown brand and surface
     an audit ("brand_reattestation" with outcome=
     "rejected_hook_not_installed"). *)
  let entity_brand_check : (string -> bool) ref =
    ref (fun _ -> false)
  let entity_brand_check_installed : bool ref = ref false

  let set_entity_brand_check f =
    entity_brand_check := f;
    entity_brand_check_installed := true

  let reset_entity_brand_check_for_testing () =
    entity_brand_check := (fun _ -> false);
    entity_brand_check_installed := false

  let from_wire s ~origin =
    if List.mem s v1_closed_brand_names then Ok s
    else if (!entity_brand_check) s then Ok s
    else if not !entity_brand_check_installed then
      Error (`Hook_not_installed s)
    else
      match origin with
      | WO_replay _ -> Error (`Unknown_brand s)
      | WO_rpc _ -> Error (`Unknown_brand s)
      | WO_snapshot { signature_verified = false; _ } ->
          Error (`Origin_disallowed "snapshot signature unverified")
      | WO_snapshot _ -> Error (`Unknown_brand s)
end

(* §17.5: test-only constructor extracted to [Brand_attestation_testing]
   in neodymem.core_testing (M11.7 slice 2). *)
