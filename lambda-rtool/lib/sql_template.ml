(* SQL template scanner (SPEC §4.2.7). See sql_template.mli.

   Slot syntax: `?:Position` where Position is one of the five fragment
   positions allowed inside a template literal. This module is the single
   source of truth for the template grammar: [Typing] uses it for
   compile-time slot extraction (static sharpening + parse-error
   elaboration) and [Eval] uses it for the dynamic case (template flowing
   through a let binding) and for fragment substitution. *)

type piece =
  | Text of string
  | Slot of Refine.sink_position

(* The closed set of position names admitted in a template body. Note
   that [SqlFragmentOrderDirection] is deliberately absent: SPEC §4.2.7
   lists exactly these five slot positions for template literals. *)
let position_names = [
  "Literal", Refine.SqlFragmentLiteral;
  "Identifier", Refine.SqlFragmentIdentifier;
  "Keyword", Refine.SqlFragmentKeyword;
  "NumericLiteral", Refine.SqlFragmentNumericLiteral;
  "LikePattern", Refine.SqlFragmentLikePattern;
]

let is_ident_char c =
  Char.equal c '_'
  || (c >= 'A' && c <= 'Z')
  || (c >= 'a' && c <= 'z')
  || (c >= '0' && c <= '9')

let parse (body : string) : (piece list, string) result =
  let len = String.length body in
  (* Names in length-descending order so "NumericLiteral" wins over
     "Literal" if both prefixed. *)
  let sorted =
    List.sort (fun (a, _) (b, _) ->
      compare (String.length b) (String.length a)) position_names in
  (* At position i in body, the prefix is "?:". Find the longest known
     position name that matches. Returns Some (pos, length of "?:Name")
     or None. *)
  let try_match_at i =
    let rec find = function
      | [] -> None
      | (name, pos) :: rest ->
        let nl = String.length name in
        if i + 2 + nl <= len
           && String.sub body (i + 2) nl = name
           (* Boundary check: the next char (if any) must not extend the
              identifier (alphanumeric or underscore). Otherwise
              "?:LiteralX" would parse as `?:Literal` followed by `X`. *)
           && (i + 2 + nl = len || not (is_ident_char body.[i + 2 + nl]))
        then Some (pos, 2 + nl)
        else find rest
    in
    find sorted
  in
  let buf = Buffer.create len in
  let flush_text acc =
    if Buffer.length buf = 0 then acc
    else begin
      let t = Text (Buffer.contents buf) in
      Buffer.clear buf;
      t :: acc
    end
  in
  let rec scan i acc =
    if i >= len then Result.Ok (List.rev (flush_text acc))
    else if i + 1 < len && body.[i] = '?' && body.[i + 1] = ':' then
      match try_match_at i with
      | Some (pos, consumed) -> scan (i + consumed) (Slot pos :: flush_text acc)
      | None ->
        (* `?:` followed by an unknown position name. Find the bad
           identifier for a useful error. *)
        let j = ref (i + 2) in
        while !j < len && is_ident_char body.[!j] do incr j done;
        let bad = String.sub body (i + 2) (!j - (i + 2)) in
        Result.Error (Printf.sprintf
          "unknown SQL template slot '?:%s' (allowed: \
           Literal, Identifier, Keyword, NumericLiteral, LikePattern)"
          bad)
    else begin
      Buffer.add_char buf body.[i];
      scan (i + 1) acc
    end
  in
  scan 0 []

let slots pieces =
  List.filter_map (function Slot p -> Some p | Text _ -> None) pieces

(* Canonical spelling of a slot position; total on the positions [parse]
   can produce. Used only on the defensive fragment-exhaustion path of
   [substitute], to reproduce the original slot text. *)
let name_of_position p =
  match
    List.find_opt (fun (_, q) -> Refine.equal_sink_position p q)
      position_names
  with
  | Some (name, _) -> name
  | None -> ""  (* unreachable for pieces produced by [parse] *)

let substitute pieces frags =
  let buf = Buffer.create 64 in
  let frags = ref frags in
  List.iter
    (function
      | Text t -> Buffer.add_string buf t
      | Slot p ->
        (match !frags with
         | (_, s) :: rest ->
           Buffer.add_string buf s;
           frags := rest
         | [] ->
           (* Defensive: callers verify arity before substituting; emit
              the slot back as text rather than failing. *)
           Buffer.add_string buf ("?:" ^ name_of_position p)))
    pieces;
  Buffer.contents buf
