(** Unit tests for the λ-RTool refinement lattice (refine.ml).

    Two layers: concrete unit tests for documented behaviors, and
    property-based tests over a small generator suite asserting lattice laws
    (reflexivity, antisymmetry, transitivity of subtype; idempotence and
    commutativity of meet/join). *)

open Lambda_rtool
open Refine

(* === Helpers === *)

let str_set xs = StringSet.of_list xs
let int_set xs = IntSet.of_list xs

let bounded a b = { lo = Bounded a; hi = Bounded b }
let from_lo n = { lo = Bounded n; hi = PosInf }
let unbounded = { lo = NegInf; hi = PosInf }
let empty_range = { lo = Bounded 1; hi = Bounded 0 }   (* canonical bot *)

(* === Enum kind === *)

let test_enum_subtype_inclusion () =
  let s_open = EnumStr (str_set ["OPEN"]) in
  let s_both = EnumStr (str_set ["OPEN"; "CLOSED"]) in
  Alcotest.(check bool) "OPEN ≤ {OPEN,CLOSED}" true (enum_subtype s_open s_both);
  Alcotest.(check bool) "{OPEN,CLOSED} ⊄ OPEN" false (enum_subtype s_both s_open)

let test_enum_subtype_reflexive () =
  let s = EnumStr (str_set ["A"; "B"; "C"]) in
  Alcotest.(check bool) "S ≤ S" true (enum_subtype s s)

let test_enum_subtype_bottom () =
  let bot = EnumBot in
  let any = EnumStr (str_set ["X"]) in
  Alcotest.(check bool) "⊥ ≤ any" true (enum_subtype bot any);
  Alcotest.(check bool) "any ⊄ ⊥" false (enum_subtype any bot)

let test_enum_meet_intersection () =
  let s1 = EnumStr (str_set ["A"; "B"; "C"]) in
  let s2 = EnumStr (str_set ["B"; "C"; "D"]) in
  match enum_meet s1 s2 with
  | EnumStr s -> Alcotest.(check (list string)) "meet preserves intersection"
                   ["B"; "C"] (StringSet.elements s)
  | _ -> Alcotest.fail "expected non-bottom meet"

let test_enum_meet_disjoint_is_bottom () =
  let s1 = EnumStr (str_set ["A"]) in
  let s2 = EnumStr (str_set ["B"]) in
  Alcotest.(check bool) "disjoint meet is bot" true (enum_is_bot (enum_meet s1 s2))

let test_enum_join_union () =
  let s1 = EnumStr (str_set ["A"; "B"]) in
  let s2 = EnumStr (str_set ["B"; "C"]) in
  match enum_join s1 s2 with
  | Some (EnumStr s) ->
    Alcotest.(check (list string)) "join is union"
      ["A"; "B"; "C"] (StringSet.elements s)
  | _ -> Alcotest.fail "expected Some union"

let test_enum_cross_base_join_drops () =
  let s_str = EnumStr (str_set ["A"]) in
  let s_int = EnumInt (int_set [1]) in
  Alcotest.(check bool) "cross-base-type join drops to top"
    true (enum_join s_str s_int = None)

(* === Range kind === *)

let test_range_subtype_inclusion () =
  Alcotest.(check bool) "[1..10] ≤ [0..100]" true
    (range_subtype (bounded 1 10) (bounded 0 100));
  Alcotest.(check bool) "[0..100] ⊄ [1..10]" false
    (range_subtype (bounded 0 100) (bounded 1 10))

let test_range_subtype_unbounded () =
  Alcotest.(check bool) "[1..10] ≤ [-∞..∞]" true
    (range_subtype (bounded 1 10) unbounded);
  Alcotest.(check bool) "[-∞..∞] ⊄ [1..10]" false
    (range_subtype unbounded (bounded 1 10))

let test_range_meet () =
  let r = range_meet (bounded 1 10) (bounded 5 15) in
  Alcotest.(check (pair int int)) "meet [1..10] [5..15] = [5..10]"
    (5, 10)
    (match r.lo, r.hi with
     | Bounded a, Bounded b -> (a, b) | _ -> (-999, -999))

let test_range_meet_disjoint_bot () =
  let r = range_meet (bounded 1 5) (bounded 10 20) in
  Alcotest.(check bool) "[1..5] ⊓ [10..20] = ⊥" true (is_range_bot r)

let test_range_join_convex_hull () =
  let r = range_join (bounded 1 5) (bounded 10 20) in
  Alcotest.(check (pair int int)) "join [1..5] [10..20] = [1..20]"
    (1, 20)
    (match r.lo, r.hi with
     | Bounded a, Bounded b -> (a, b) | _ -> (-999, -999))

let test_range_canonicalize () =
  let r = canonicalize_range { lo = Bounded min_int; hi = Bounded max_int } in
  Alcotest.(check bool) "min_int canonicalizes to NegInf" true (r.lo = NegInf);
  Alcotest.(check bool) "max_int canonicalizes to PosInf" true (r.hi = PosInf)

(* === Range arithmetic === *)

let assert_hull msg expected_lo expected_hi result =
  match result with
  | Hull r ->
    let actual = (r.lo, r.hi) in
    let expected = (expected_lo, expected_hi) in
    if actual <> expected then
      Alcotest.fail (Printf.sprintf "%s: expected hull but bounds mismatched" msg)
  | HullOverflow _ ->
    Alcotest.fail (Printf.sprintf "%s: expected Hull, got HullOverflow" msg)

let test_range_add_safe () =
  assert_hull "[1..10]+[2..3] = [3..13]"
    (Bounded 3) (Bounded 13)
    (range_add (bounded 1 10) (bounded 2 3))

let test_range_add_overflow () =
  let big = bounded (max_int - 1) max_int in
  let one = bounded 1 1 in
  match range_add big one with
  | HullOverflow _ -> ()
  | Hull _ -> Alcotest.fail "expected HullOverflow on max_int + 1"

let test_range_sub () =
  assert_hull "[10..20] - [3..5] = [5..17]"
    (Bounded 5) (Bounded 17)
    (range_sub (bounded 10 20) (bounded 3 5))

let test_range_mul () =
  assert_hull "[2..3] * [4..5] = [8..15]"
    (Bounded 8) (Bounded 15)
    (range_mul (bounded 2 3) (bounded 4 5))

let test_range_mul_negative () =
  assert_hull "[-2..3] * [-4..5] = [-12..15]"
    (Bounded (-12)) (Bounded 15)
    (range_mul (bounded (-2) 3) (bounded (-4) 5))

let test_range_neg () =
  assert_hull "-[1..10] = [-10..-1]"
    (Bounded (-10)) (Bounded (-1))
    (range_neg (bounded 1 10))

let test_range_div_total_zero () =
  let r = range_div (bounded 5 10) (bounded 0 0) in
  (* n / 0 = 0 (total) *)
  Alcotest.(check bool) "[5..10] / [0..0] = [0..0]" true
    (r.lo = Bounded 0 && r.hi = Bounded 0)

let test_range_div_simple () =
  let r = range_div (bounded 10 100) (bounded 2 5) in
  (* 10/5 = 2, 100/2 = 50, with slack of 1: [1..51] *)
  match r.lo, r.hi with
  | Bounded a, Bounded b ->
    Alcotest.(check bool)
      (Printf.sprintf "[10..100]/[2..5] result [%d..%d] reasonable" a b)
      true (a <= 2 && b >= 50)
  | _ -> Alcotest.fail "expected bounded result"

let test_range_mod_positive_divisor () =
  let r = range_mod (bounded 0 100) (bounded 1 7) in
  (* x mod y for y in [1..7] is in [0..6] *)
  match r.lo, r.hi with
  | Bounded a, Bounded b ->
    Alcotest.(check bool)
      (Printf.sprintf "[0..100] mod [1..7] = [%d..%d] should contain [0..6]" a b)
      true (a <= 0 && b >= 6)
  | _ -> Alcotest.fail "expected bounded result"

let test_range_mod_zero_divisor () =
  let r = range_mod (bounded 5 10) (bounded 0 0) in
  Alcotest.(check bool) "n mod 0 = 0" true
    (r.lo = Bounded 0 && r.hi = Bounded 0)

(* === Pattern kind === *)

let test_pattern_subtype_reflexive () =
  Alcotest.(check bool) "PatUUID ≤ PatUUID" true
    (pattern_subtype PatUUID PatUUID)

let test_pattern_subtype_anti_chain () =
  Alcotest.(check bool) "UUID ⊄ Email" false
    (pattern_subtype PatUUID PatEmail);
  Alcotest.(check bool) "Email ⊄ UUID" false
    (pattern_subtype PatEmail PatUUID)

let test_pattern_meet_distinct_is_bot () =
  Alcotest.(check bool) "UUID ⊓ Email = bot" true
    (pattern_is_bot (pattern_meet PatUUID PatEmail))

let test_pattern_join_distinct_drops () =
  Alcotest.(check bool) "UUID ⊔ Email drops to top" true
    (pattern_join PatUUID PatEmail = None)

let test_pattern_name_roundtrip () =
  let names = [PatUUID; PatEmail; PatURL; PatJWT; PatSlug] in
  List.iter (fun p ->
    let s = pattern_to_name p in
    Alcotest.(check (option string))
      (Printf.sprintf "%s roundtrip" s)
      (Some s)
      (Option.map pattern_to_name (pattern_of_name s)))
    names

(* === Brand kind === *)

let test_brand_subtype_reflexive () =
  Alcotest.(check bool) "UserId ≤ UserId" true
    (brand_subtype (Brand "UserId") (Brand "UserId"))

let test_brand_subtype_disjoint () =
  Alcotest.(check bool) "UserId ⊄ OrderId" false
    (brand_subtype (Brand "UserId") (Brand "OrderId"))

let test_brand_meet_distinct () =
  Alcotest.(check bool) "UserId ⊓ OrderId = bot" true
    (brand_is_bot (brand_meet (Brand "UserId") (Brand "OrderId")))

(* === Taint kind === *)

let test_taint_sink_final_subtype_raw () =
  Alcotest.(check bool) "SQL[Final] ≤ raw" true
    (taint_subtype (Sink ("SQL", SqlFinal)) Raw)

let test_taint_sink_fragment_not_subtype_raw () =
  Alcotest.(check bool) "SQL[Fragment(Literal)] ⊄ raw" false
    (taint_subtype (Sink ("SQL", SqlFragmentLiteral)) Raw)

let test_taint_sink_position_anti_chain () =
  Alcotest.(check bool) "SQL[Lit] ⊄ SQL[Ident]" false
    (taint_subtype (Sink ("SQL", SqlFragmentLiteral))
                   (Sink ("SQL", SqlFragmentIdentifier)))

let test_taint_plaintext_incomparable () =
  Alcotest.(check bool) "plaintext ⊄ raw" false
    (taint_subtype Plaintext Raw);
  Alcotest.(check bool) "raw ⊄ plaintext" false
    (taint_subtype Raw Plaintext);
  Alcotest.(check bool) "plaintext ⊄ SQL[Final]" false
    (taint_subtype Plaintext (Sink ("SQL", SqlFinal)))

let test_taint_join_cross_position_drops () =
  Alcotest.(check bool) "SQL[Lit] ⊔ SQL[Ident] drops to top" true
    (taint_join (Sink ("SQL", SqlFragmentLiteral))
                (Sink ("SQL", SqlFragmentIdentifier)) = None)

(* === Composite refinement === *)

let test_composite_subtype_componentwise () =
  let r1 = {
    top with
    enum = Some (EnumStr (str_set ["A"]));
    brand = Some (Brand "UserId");
  } in
  let r2 = {
    top with
    enum = Some (EnumStr (str_set ["A"; "B"]));
    brand = Some (Brand "UserId");
  } in
  Alcotest.(check bool) "{A}, :UserId ≤ {A,B}, :UserId" true (subtype r1 r2)

let test_composite_subtype_top_absorbs () =
  let refined = of_brand "UserId" in
  Alcotest.(check bool) "any ≤ top" true (subtype refined top);
  Alcotest.(check bool) "top ⊄ refined" false (subtype top refined)

let test_composite_meet_carries_components () =
  let r1 = of_brand "UserId" in
  let r2 = of_pattern PatUUID in
  let m = meet r1 r2 in
  Alcotest.(check bool) "meet carries brand" true (m.brand = Some (Brand "UserId"));
  Alcotest.(check bool) "meet carries pattern" true (m.pattern = Some PatUUID)

let test_composite_bottom_propagation () =
  let r1 = of_brand "UserId" in
  let r2 = of_brand "OrderId" in
  let m = meet r1 r2 in
  Alcotest.(check bool) "distinct brands meet has bottom component" true
    (has_bottom_component m)

let test_composite_join_drops_distinct () =
  let r1 = of_brand "UserId" in
  let r2 = of_brand "OrderId" in
  let j = join r1 r2 in
  Alcotest.(check bool) "distinct brands join drops brand" true (j.brand = None)

let test_composite_top_is_top () =
  Alcotest.(check bool) "top.is_top" true (is_top top);
  Alcotest.(check bool) "of_brand isn't top" false (is_top (of_brand "X"))

(* === Pretty printing === *)

let test_pretty_top_is_empty () =
  Alcotest.(check string) "pretty top = \"\"" "" (pretty top)

let test_pretty_brand () =
  Alcotest.(check string) "pretty brand" ":UserId" (pretty (of_brand "UserId"))

let test_pretty_pattern () =
  Alcotest.(check string) "pretty pattern" "pat=UUID"
    (pretty (of_pattern PatUUID))

let test_pretty_taint_sink () =
  Alcotest.(check string) "pretty taint with position"
    "sink=SQL[Fragment(Literal)]"
    (pretty (of_taint (Sink ("SQL", SqlFragmentLiteral))))

let test_pretty_range () =
  Alcotest.(check string) "[1..100]" "1..100" (pretty_range (bounded 1 100));
  Alcotest.(check string) "[0..∞]" "0..∞" (pretty_range (from_lo 0));
  Alcotest.(check string) "⊥" "⊥" (pretty_range empty_range)

(* === Property-based lattice law tests === *)

(* QCheck generators for refinements *)

let gen_str_set =
  QCheck.Gen.(map (fun xs -> StringSet.of_list xs)
                (list_size (1 -- 4) (oneof_list ["A"; "B"; "C"; "D"; "E"])))

let gen_int_set =
  QCheck.Gen.(map (fun xs -> IntSet.of_list xs)
                (list_size (1 -- 4) (oneof_list [1; 2; 3; 4; 5])))

let gen_enum =
  QCheck.Gen.oneof_weighted [
    3, QCheck.Gen.map (fun s -> EnumStr s) gen_str_set;
    3, QCheck.Gen.map (fun s -> EnumInt s) gen_int_set;
    1, QCheck.Gen.return EnumBot;
  ]

let gen_endpoint =
  QCheck.Gen.oneof_weighted [
    1, QCheck.Gen.return NegInf;
    1, QCheck.Gen.return PosInf;
    4, QCheck.Gen.map (fun n -> Bounded n) (QCheck.Gen.int_range (-50) 50);
  ]

let gen_range =
  QCheck.Gen.(
    let* lo = gen_endpoint in
    let* hi = gen_endpoint in
    return { lo; hi })

let gen_pattern =
  QCheck.Gen.oneof_list
    [PatUUID; PatEmail; PatURL; PatSlug; PatJWT;
     PatIntegerString; PatDecimalString; PatHex; PatBot]

let gen_brand =
  QCheck.Gen.oneof_weighted [
    1, QCheck.Gen.return BrandBot;
    4, QCheck.Gen.map (fun s -> Brand s) (QCheck.Gen.oneof_list ["UserId"; "OrderId"; "PostId"]);
  ]

let gen_sink_position =
  QCheck.Gen.oneof_list [
    SqlFragmentLiteral; SqlFragmentIdentifier; SqlFinal;
    HtmlBody; UrlScheme; PathComponent; NoPosition;
  ]

let gen_taint =
  QCheck.Gen.oneof_weighted [
    2, QCheck.Gen.return Raw;
    1, QCheck.Gen.return Plaintext;
    1, QCheck.Gen.return TaintBot;
    4, QCheck.Gen.(
        let* s = oneof_list ["SQL"; "Shell"; "HTML"; "URL"; "Path"] in
        let* p = gen_sink_position in
        return (Sink (s, p)));
  ]

let gen_t =
  QCheck.Gen.(
    let opt g = oneof_weighted [1, return None; 3, map (fun x -> Some x) g] in
    let* enum = opt gen_enum in
    let* range = opt gen_range in
    let* length = opt gen_range in
    let* pattern = opt gen_pattern in
    let* brand = opt gen_brand in
    let* taint = opt gen_taint in
    return { enum; range; length; pattern; brand; taint })

let arb_t = QCheck.make gen_t
let arb_range = QCheck.make gen_range
let arb_enum = QCheck.make gen_enum

let qprop n name arb prop =
  QCheck.Test.make ~count:n ~name arb prop |> QCheck_alcotest.to_alcotest

(* Lattice laws *)

let prop_subtype_reflexive =
  qprop 500 "subtype: reflexive" arb_t (fun t -> subtype t t)

let prop_subtype_top_max =
  qprop 500 "subtype: any ≤ top" arb_t (fun t -> subtype t top)

(* Use semantic equivalence (mutual subtype) rather than structural [equal]:
   non-canonical bottoms (e.g. {lo=Bounded 5; hi=Bounded 3}) are equivalent
   under the lattice but not structurally equal. *)
let prop_meet_idempotent =
  qprop 500 "meet: idempotent" arb_t (fun t -> equiv (meet t t) t)

let prop_meet_commutative =
  qprop 500 "meet: commutative" QCheck.(pair arb_t arb_t)
    (fun (a, b) -> equiv (meet a b) (meet b a))

let prop_join_idempotent =
  qprop 500 "join: idempotent" arb_t (fun t -> equiv (join t t) t)

let prop_join_commutative =
  qprop 500 "join: commutative" QCheck.(pair arb_t arb_t)
    (fun (a, b) -> equiv (join a b) (join b a))

(* Galois: a ≤ b ⇒ meet a b ≡ a, join a b ≡ b *)
let prop_meet_below =
  qprop 500 "meet: lower bound" QCheck.(pair arb_t arb_t)
    (fun (a, b) -> subtype (meet a b) a && subtype (meet a b) b)

let prop_join_above =
  qprop 500 "join: upper bound" QCheck.(pair arb_t arb_t)
    (fun (a, b) -> subtype a (join a b) && subtype b (join a b))

(* Range subtype reflexive (skip bottom because lo > hi makes range_subtype
   trivially true on the left, which is not interesting reflexivity). *)
let prop_range_subtype_reflexive =
  qprop 500 "range: subtype reflexive" arb_range (fun r ->
    range_subtype r r)

(* Enum subtype reflexive *)
let prop_enum_subtype_reflexive =
  qprop 500 "enum: subtype reflexive" arb_enum (fun e ->
    enum_subtype e e)

(* Transitivity of subtype *)
let prop_subtype_transitive =
  qprop 1000 "subtype: transitive" QCheck.(triple arb_t arb_t arb_t)
    (fun (a, b, c) ->
      not (subtype a b && subtype b c) || subtype a c)

(* Antisymmetry: a ≡ b iff a ≤ b ∧ b ≤ a (definitionally true under equiv,
   but worth checking that equiv is a real equivalence relation by testing
   reflexivity and symmetry on equiv directly). *)
let prop_equiv_reflexive =
  qprop 500 "equiv: reflexive" arb_t (fun t -> equiv t t)

let prop_equiv_symmetric =
  qprop 500 "equiv: symmetric" QCheck.(pair arb_t arb_t)
    (fun (a, b) -> equiv a b = equiv b a)

(* Absorption laws *)
let prop_absorption_meet_join =
  qprop 500 "absorption: a ⊓ (a ⊔ b) ≡ a" QCheck.(pair arb_t arb_t)
    (fun (a, b) -> equiv (meet a (join a b)) a)

let prop_absorption_join_meet =
  qprop 500 "absorption: a ⊔ (a ⊓ b) ≡ a" QCheck.(pair arb_t arb_t)
    (fun (a, b) -> equiv (join a (meet a b)) a)

(* Galois: a ≤ b ⇒ meet a b ≡ a, join a b ≡ b. *)
let prop_galois_meet =
  qprop 500 "Galois: a ≤ b ⇒ a ⊓ b ≡ a" QCheck.(pair arb_t arb_t)
    (fun (a, b) -> not (subtype a b) || equiv (meet a b) a)

let prop_galois_join =
  qprop 500 "Galois: a ≤ b ⇒ a ⊔ b ≡ b" QCheck.(pair arb_t arb_t)
    (fun (a, b) -> not (subtype a b) || equiv (join a b) b)

(* Boundary tests on extreme integer endpoints. These caught real bugs in
   range_div slack-of-1 and range_mod abs(min_int) prior to this commit. *)
let test_range_div_min_int_boundary () =
  let r = range_div (bounded min_int min_int) (bounded 1 1) in
  match r.lo, r.hi with
  | NegInf, _ -> ()      (* slack underflow correctly promotes to NegInf *)
  | Bounded n, _ when n <= min_int + 1 -> ()
  | x, _ ->
    Alcotest.fail
      (Printf.sprintf "range_div min_int boundary: lo=%s wraps incorrectly"
        (match x with
         | NegInf -> "-∞" | PosInf -> "∞" | Bounded n -> string_of_int n))

let test_range_div_max_int_boundary () =
  let r = range_div (bounded max_int max_int) (bounded 1 1) in
  match r.hi with
  | PosInf -> ()
  | Bounded n when n >= max_int - 1 -> ()
  | x ->
    Alcotest.fail
      (Printf.sprintf "range_div max_int boundary: hi=%s wraps incorrectly"
        (match x with
         | NegInf -> "-∞" | PosInf -> "∞" | Bounded n -> string_of_int n))

let test_range_mod_min_int_divisor () =
  (* Divisor includes min_int. Result magnitude should be bounded by |min_int|-1
     which doesn't fit, so the result range should reach to PosInf/NegInf, not
     collapse to bottom. *)
  let r = range_mod (bounded 0 100) (bounded min_int (-1)) in
  Alcotest.(check bool)
    "range_mod with min_int divisor must not collapse to bot"
    false (is_range_bot r)

(* range_meet on disjoint non-bot ranges produces canonical bot *)
let test_range_meet_disjoint_canonical () =
  let r = range_meet (bounded 3 5) (bounded 7 10) in
  Alcotest.(check bool) "disjoint meet is canonical bot" true
    (r.lo = Bounded 1 && r.hi = Bounded 0)

(* Final ≤ Raw rule: meet is Sink, join is Raw *)
let test_taint_final_raw_meet () =
  Alcotest.(check bool) "SQL[Final] ⊓ Raw = SQL[Final]" true
    (equal_taint_label
      (taint_meet (Sink ("SQL", SqlFinal)) Raw)
      (Sink ("SQL", SqlFinal)))

let test_taint_final_raw_join () =
  Alcotest.(check (option string)) "SQL[Final] ⊔ Raw = Raw"
    (Some "Raw")
    (Option.map (fun x -> match x with
       | Raw -> "Raw"
       | Plaintext -> "Plaintext"
       | TaintBot -> "TaintBot"
       | Sink (s, _) -> "Sink:" ^ s)
      (taint_join (Sink ("SQL", SqlFinal)) Raw))

(* Cross-base enum bot ⊔ bot stays bot, not top *)
let test_enum_join_empty_str_empty_int () =
  let s = EnumStr StringSet.empty in
  let i = EnumInt IntSet.empty in
  match enum_join s i with
  | Some x -> Alcotest.(check bool) "empty-str ⊔ empty-int is bot" true
                (enum_is_bot x)
  | None -> Alcotest.fail "expected Some bot, got None (top)"

(* === Test suite registration === *)

let () =
  Alcotest.run "refine" [
    "enum", [
      "subtype-inclusion", `Quick, test_enum_subtype_inclusion;
      "subtype-reflexive", `Quick, test_enum_subtype_reflexive;
      "subtype-bottom", `Quick, test_enum_subtype_bottom;
      "meet-intersection", `Quick, test_enum_meet_intersection;
      "meet-disjoint-bot", `Quick, test_enum_meet_disjoint_is_bottom;
      "join-union", `Quick, test_enum_join_union;
      "cross-base-join-drops", `Quick, test_enum_cross_base_join_drops;
    ];
    "range", [
      "subtype-inclusion", `Quick, test_range_subtype_inclusion;
      "subtype-unbounded", `Quick, test_range_subtype_unbounded;
      "meet", `Quick, test_range_meet;
      "meet-disjoint-bot", `Quick, test_range_meet_disjoint_bot;
      "join-convex-hull", `Quick, test_range_join_convex_hull;
      "canonicalize", `Quick, test_range_canonicalize;
    ];
    "range-arith", [
      "add-safe", `Quick, test_range_add_safe;
      "add-overflow", `Quick, test_range_add_overflow;
      "sub", `Quick, test_range_sub;
      "mul", `Quick, test_range_mul;
      "mul-negative", `Quick, test_range_mul_negative;
      "neg", `Quick, test_range_neg;
      "div-zero-total", `Quick, test_range_div_total_zero;
      "div-simple", `Quick, test_range_div_simple;
      "mod-positive", `Quick, test_range_mod_positive_divisor;
      "mod-zero", `Quick, test_range_mod_zero_divisor;
    ];
    "pattern", [
      "subtype-reflexive", `Quick, test_pattern_subtype_reflexive;
      "subtype-anti-chain", `Quick, test_pattern_subtype_anti_chain;
      "meet-distinct-bot", `Quick, test_pattern_meet_distinct_is_bot;
      "join-distinct-drops", `Quick, test_pattern_join_distinct_drops;
      "name-roundtrip", `Quick, test_pattern_name_roundtrip;
    ];
    "brand", [
      "subtype-reflexive", `Quick, test_brand_subtype_reflexive;
      "subtype-disjoint", `Quick, test_brand_subtype_disjoint;
      "meet-distinct", `Quick, test_brand_meet_distinct;
    ];
    "taint", [
      "final-leq-raw", `Quick, test_taint_sink_final_subtype_raw;
      "fragment-not-leq-raw", `Quick, test_taint_sink_fragment_not_subtype_raw;
      "position-anti-chain", `Quick, test_taint_sink_position_anti_chain;
      "plaintext-incomparable", `Quick, test_taint_plaintext_incomparable;
      "join-cross-position-drops", `Quick, test_taint_join_cross_position_drops;
    ];
    "composite", [
      "subtype-componentwise", `Quick, test_composite_subtype_componentwise;
      "subtype-top-absorbs", `Quick, test_composite_subtype_top_absorbs;
      "meet-carries", `Quick, test_composite_meet_carries_components;
      "bottom-propagation", `Quick, test_composite_bottom_propagation;
      "join-drops-distinct", `Quick, test_composite_join_drops_distinct;
      "top-is-top", `Quick, test_composite_top_is_top;
    ];
    "pretty", [
      "top-empty", `Quick, test_pretty_top_is_empty;
      "brand", `Quick, test_pretty_brand;
      "pattern", `Quick, test_pretty_pattern;
      "taint-sink", `Quick, test_pretty_taint_sink;
      "range", `Quick, test_pretty_range;
    ];
    "lattice-laws", [
      prop_subtype_reflexive;
      prop_subtype_top_max;
      prop_subtype_transitive;
      prop_meet_idempotent;
      prop_meet_commutative;
      prop_join_idempotent;
      prop_join_commutative;
      prop_meet_below;
      prop_join_above;
      prop_equiv_reflexive;
      prop_equiv_symmetric;
      prop_absorption_meet_join;
      prop_absorption_join_meet;
      prop_galois_meet;
      prop_galois_join;
      prop_range_subtype_reflexive;
      prop_enum_subtype_reflexive;
    ];
    "boundaries", [
      "div-min-int", `Quick, test_range_div_min_int_boundary;
      "div-max-int", `Quick, test_range_div_max_int_boundary;
      "mod-min-int-divisor", `Quick, test_range_mod_min_int_divisor;
      "meet-disjoint-canonical", `Quick, test_range_meet_disjoint_canonical;
      "final-raw-meet", `Quick, test_taint_final_raw_meet;
      "final-raw-join", `Quick, test_taint_final_raw_join;
      "enum-empty-bot", `Quick, test_enum_join_empty_str_empty_int;
    ];
  ]
