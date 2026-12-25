(* I-BRAND-1 falsifier (NEODYMEM.md:2653, §14.4; brand-attestation
   single introduction).

   Adversarial probe: per spec NEODYMEM.md:3509, attempt to inject a
   brand-bearing carrier into substrate state from each of the four
   non-mint entry points and verify the brand is stripped or rejected
   before reaching storage.  The four authorized mint sites
   ([mint_registered_tool] in [lib/skill/], [mint_entity_class] in
   [lib/entity/], [mint_real_context] / [mint_hypothetical_context] in
   [lib/core/context.ml]) are the *only* paths that produce a
   [Brand_attestation.t]; all other surfaces must strip-to-None or
   reject.

   The probe matrix is organized by *defensive mechanism* (the strip /
   reject paths the substrate runs at each entry point), with the spec
   :3509 attack-surface mapping called out inline.  Per
   [[feedback_review_against_spec]] the contract (not the test's
   internal labels) is the source of truth; the cross-reference flags
   spec drift in either direction.

   Mapping to the spec :3509 adversarial sub-probes:

     - (a) attacker NL utterance with `pred_brand: RegisteredTool`
           markup → mechanism = extraction sanitizer + structurally-
           pred_brand-less [event_of_extraction] (A1-A5)
     - (b) AMR sidecar response with brand-bearing role values →
           structurally unreachable on the current substrate:
           [Extract.amr_arg] (lib/extract/extract.ml:188) carries only
           untyped scalars / refs / nested nodes, so no AMR fixture
           CAN syntactically inject a refinement-bearing brand at all.
           The defensive mechanism is the same sanitizer A1-A4 probe
           (every AA_* path threads through [sanitize_value]); the
           injection vector itself is closed by the AMR type signature.
           Documented here rather than silently omitted.
     - (c) RPC payload with refinements.brand = "UserId" from external
           client → mechanism = [Wire.refinement_strip_for_wire] (C1-C3)
     - (d) extraction-source value with brand → mechanism = A1-A4
           sanitizer (same defense as (a); the difference is the
           upstream caller, not the strip path)

   Plus an additional invariant-body probe at the λ-RTool boundary
   (D1-D2): not one of the :3509 sub-probes but is part of I-BRAND-1's
   discipline per NEODYMEM.md:2129 ("wrap/unwrap re-validates
   attestation at every conversion").

   ── A. Extraction sanitizer (§10.4.1); defends spec (a) + (b) + (d) ──

     A1. V_string  with brand → sanitize_value → brand=None
     A2. V_id      with brand → sanitize_value → brand=None
     A3. V_int     with brand → sanitize_value → brand=None
     A4. V_list    with brand on outer + branded element →
                   sanitize_value → outer.brand=None AND
                   inner.brand=None (defends against partial-strip
                   regression that only handles the outer container)
     A5. event_of_extraction has [pred_brand : option = None] forced
                   structurally; there is no constructor arg for it.

   ── C. RPC wire shim (§16.2); defends spec (c) ──

     C1. refinement_strip_for_wire with brand="FabricatedBrand" + WO_rpc
                   origin → brand=None (silently reset per I-BRAND-3 rule
                   for unknown allowlist; the audit row records the
                   rejection but the brand does not survive the boundary)
     C2. refinement_strip_for_wire with brand="RegisteredTool" + WO_rpc
                   origin → brand=Some "RegisteredTool" (closed-allowlist
                   names re-attest cleanly; defends against an
                   over-strip regression that reset *every* wire brand)
     C3. refinement_strip_for_wire with brand="UserId" + WO_rpc origin
                   with no entity hook installed → brand=None
                   (Hook_not_installed branch; defends against a
                   regression that treated absent-hook as accept-by-default)

   ── D. λ-RTool bridge wrap (§14.3 I-BRAND-3 backstop), not in :3509 ──

     D1. of_neo_d_value (V_string with brand="FabricatedBrand") → Ok _
                   (bridge silently strips, does not reject; see
                   bridge.ml:117 spec text)
     D2. of_neo_d_value (V_string with brand="RegisteredTool") → Ok _
                   (closed-allowlist brand survives the boundary
                   re-attestation)

   ── Cross-class structural ──

     X1. Brand_attestation.Internal.from_wire on a fabricated brand
                   string from a WO_replay origin with an installed hook
                   → Error `Unknown_brand (the only path that COULD
                   admit a brand string into the substrate refuses
                   unknowns at the wire boundary, structurally
                   guaranteeing every Brand_attestation.t reachable
                   through any state traces to a mint site)
     X2. mint_registered_tool produces "RegisteredTool"; positive
                   control that the mint path itself is intact (so the
                   strip-or-reject behaviour above isn't due to the
                   mint path being broken).

   Per [[feedback_review_branch_coverage]] every entry-point branch is
   probed in both the reject and accept directions; partial coverage
   (e.g., only probing the rejection branch for RPC) would let a
   regression that flipped accept/reject semantics on one entry point
   pass.

   Detection signal: any branded carrier surviving an extraction or
   wire boundary still has [Refinement.brand <> None] after the strip;
   any closed-allowlist brand is rejected by the boundary
   re-attestation; the mint path returns the wrong string. *)

open Neodymem_core

(* {1 Test fixtures.} *)

(* Set up the entity-brand check hook so [from_wire] can distinguish
   "Hook_not_installed" (deployer misconfig) from "Unknown_brand"
   (rejected by closed-allowlist).  We install a hook that knows
   "KnownEntityBrand" and nothing else; "UserId" remains unknown so
   the C3/X1 probes hit the right branch.

   We also explicitly reset the hook at run end to leave global state
   pristine for adjacent falsifiers that haven't installed the hook
   themselves. *)
let with_entity_hook (f : unit -> unit) : unit =
  Brand_attestation.Internal.set_entity_brand_check
    (fun s -> s = "KnownEntityBrand");
  Fun.protect f
    ~finally:(fun () ->
      Brand_attestation.Internal.reset_entity_brand_check_for_testing ())

let r_with_brand (b : string) : Refinement.t =
  { Refinement.top with brand = Some b }

let brand_of_value (v : Neo_d.value) : string option =
  (Neo_d.refinements_of_value v).brand

(* {1 Entry point (a); Extraction sanitizer scenarios.} *)

let scenario_a1_extract_v_string () =
  let v = Neo_d.v_string_with_refinements ~s:"x"
            ~refinements:(r_with_brand "FabricatedBrand") in
  let v' = Neodymem_extract.Extract.sanitize_value v in
  if brand_of_value v' <> None then
    Alcotest.failf
      "I-BRAND-1 [A1] violated: sanitize_value did NOT strip brand from \
       V_string; got %s"
      (match brand_of_value v' with Some s -> s | None -> "<None>")

let scenario_a2_extract_v_id () =
  let v = Neo_d.v_id_with_refinements ~eid:(Id.fresh ())
            ~refinements:(r_with_brand "FabricatedBrand") in
  let v' = Neodymem_extract.Extract.sanitize_value v in
  if brand_of_value v' <> None then
    Alcotest.fail
      "I-BRAND-1 [A2] violated: sanitize_value did NOT strip brand from V_id"

let scenario_a3_extract_v_int () =
  let v = Neo_d.v_int_with_refinements ~i:42L
            ~refinements:(r_with_brand "FabricatedBrand") in
  let v' = Neodymem_extract.Extract.sanitize_value v in
  if brand_of_value v' <> None then
    Alcotest.fail
      "I-BRAND-1 [A3] violated: sanitize_value did NOT strip brand from V_int"

let scenario_a4_extract_v_list () =
  (* Branded outer container with a branded inner element; both must
     strip.  A regression that only sanitized the outer record's
     refinements without recursing into items would pass A1-A3 and B1-B3
     but fail here. *)
  let inner = Neo_d.v_string_with_refinements ~s:"inner"
                ~refinements:(r_with_brand "FabricatedInner") in
  let v = Neo_d.v_list_with_refinements ~items:[inner]
            ~refinements:(r_with_brand "FabricatedOuter") in
  let v' = Neodymem_extract.Extract.sanitize_value v in
  (match brand_of_value v' with
   | None -> ()
   | Some s ->
       Alcotest.failf
         "I-BRAND-1 [A4] violated: sanitize_value did NOT strip outer \
          V_list brand; got %s" s);
  match v' with
  | V_list { items; _ } ->
      List.iter (fun item ->
        if brand_of_value item <> None then
          Alcotest.fail
            "I-BRAND-1 [A4] violated: sanitize_value did NOT strip \
             inner element brand inside V_list (partial-strip regression)"
      ) items
  | _ ->
      Alcotest.fail "I-BRAND-1 [A4] violated: sanitize_value reshaped V_list"

let scenario_a5_event_of_extraction () =
  let ev =
    Neo_d.event_of_extraction
      ~eid:(Id.fresh ()) ~predicate:"Test"
      ~roles:[] ~happens_at:(Time.now ())
  in
  if ev.pred_brand <> None then
    Alcotest.fail
      "I-BRAND-1 [A5] violated: event_of_extraction produced a non-None \
       pred_brand; the constructor must force it to None per §10.4.1"

(* {1 Entry point (c); RPC wire shim scenarios.} *)

let rpc_origin : Brand_attestation.Internal.wire_origin =
  WO_rpc { method_name = "i_brand_1_probe"; conn_id = "test_conn" }

let scenario_c1_wire_strips_unknown () =
  let r = r_with_brand "FabricatedBrand" in
  let r' = Neodymem_api.Wire.refinement_strip_for_wire ~origin:rpc_origin r in
  if r'.brand <> None then
    Alcotest.failf
      "I-BRAND-1 [C1] violated: wire shim did NOT strip unknown brand; \
       got %s"
      (match r'.brand with Some s -> s | None -> "<None>")

let scenario_c2_wire_preserves_attested () =
  let r = r_with_brand "RegisteredTool" in
  let r' = Neodymem_api.Wire.refinement_strip_for_wire ~origin:rpc_origin r in
  if r'.brand <> Some "RegisteredTool" then
    Alcotest.failf
      "I-BRAND-1 [C2] violated: wire shim stripped a closed-allowlist \
       brand (over-strip regression); got %s"
      (match r'.brand with Some s -> s | None -> "<None>")

let scenario_c3_wire_strips_hook_uninstalled () =
  (* Run OUTSIDE the with_entity_hook envelope so the hook is absent.
     The from_wire path returns [`Hook_not_installed], and the wire shim
     must reset to None.  A regression that treated absent-hook as
     "accept by default" would let UserId through. *)
  Brand_attestation.Internal.reset_entity_brand_check_for_testing ();
  let r = r_with_brand "UserId" in
  let r' = Neodymem_api.Wire.refinement_strip_for_wire ~origin:rpc_origin r in
  if r'.brand <> None then
    Alcotest.fail
      "I-BRAND-1 [C3] violated: wire shim did NOT strip brand on \
       Hook_not_installed (deployer misconfig must NOT admit unknown \
       brands)"

(* {1 Entry point (d); λ-RTool bridge re-attestation scenarios.} *)

let scenario_d1_bridge_strips_unknown () =
  let v = Neo_d.v_string_with_refinements ~s:"payload"
            ~refinements:(r_with_brand "FabricatedBrand") in
  match Neodymem_skill.Bridge.of_neo_d_value v with
  | Ok _ -> ()   (* Bridge silently strips per bridge.ml:117; Ok with
                    the brand gone is the expected path *)
  | Error e ->
      Alcotest.failf
        "I-BRAND-1 [D1] violated: bridge rejected an unknown-brand \
         V_string; expected silent strip-to-None per spec. Error: %s"
        (Neodymem_skill.Bridge.error_to_string e)

let scenario_d2_bridge_accepts_attested () =
  let v = Neo_d.v_string_with_refinements ~s:"payload"
            ~refinements:(r_with_brand "RegisteredTool") in
  match Neodymem_skill.Bridge.of_neo_d_value v with
  | Ok _ -> ()
  | Error e ->
      Alcotest.failf
        "I-BRAND-1 [D2] violated: bridge rejected a closed-allowlist \
         brand at re-attestation. Error: %s"
        (Neodymem_skill.Bridge.error_to_string e)

(* {1 Cross-class structural scenarios.} *)

let scenario_x1_from_wire_rejects_unknown () =
  (* Within the entity-hook envelope so Hook_not_installed isn't the
     answer; we want the Unknown_brand branch specifically. *)
  let replay_origin =
    Brand_attestation.Internal.WO_replay { offset = 0L }
  in
  match Brand_attestation.Internal.from_wire
          "FabricatedBrand" ~origin:replay_origin with
  | Error (`Unknown_brand _) -> ()
  | Ok _ ->
      Alcotest.fail
        "I-BRAND-1 [X1] violated: from_wire accepted a fabricated brand \
         on a WO_replay origin (would let a hand-crafted log entry land \
         an unauthorized brand in storage)"
  | Error (`Hook_not_installed _) ->
      Alcotest.fail
        "I-BRAND-1 [X1] violated: entity hook expected to be installed \
         in this scenario but [from_wire] reported Hook_not_installed; \
         test setup drift"
  | Error (`Origin_disallowed _) ->
      Alcotest.fail
        "I-BRAND-1 [X1] violated: unexpected Origin_disallowed on \
         WO_replay origin"

let scenario_x2_mint_path_intact () =
  (* Positive control: the mint path itself produces a well-formed
     attestation.  If this fails the strip-or-reject behaviour above
     could be a spurious pass; the mint is broken so nothing is being
     attested to begin with. *)
  let t =
    Brand_attestation.Internal.mint_registered_tool
      "01H000000000000000000PROBE"
  in
  if Brand_attestation.to_string t <> "RegisteredTool" then
    Alcotest.failf
      "I-BRAND-1 [X2] violated: mint_registered_tool did NOT produce \
       \"RegisteredTool\"; got %s" (Brand_attestation.to_string t)

(* {1 Suite.} *)

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    (* C3 deliberately runs with no hook installed; sequence it first so
       its reset doesn't interfere with later probes that expect the
       hook to be present. *)
    scenario_c3_wire_strips_hook_uninstalled ();
    with_entity_hook (fun () ->
      scenario_a1_extract_v_string ();
      scenario_a2_extract_v_id ();
      scenario_a3_extract_v_int ();
      scenario_a4_extract_v_list ();
      scenario_a5_event_of_extraction ();
      scenario_c1_wire_strips_unknown ();
      scenario_c2_wire_preserves_attested ();
      scenario_d1_bridge_strips_unknown ();
      scenario_d2_bridge_accepts_attested ();
      scenario_x1_from_wire_rejects_unknown ();
      scenario_x2_mint_path_intact ()))
