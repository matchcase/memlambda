(* Parser for λ-Tool *)

%{
open Syntax

let make_loc startpos endpos = {
  start_line = startpos.Lexing.pos_lnum;
  start_col = startpos.Lexing.pos_cnum - startpos.Lexing.pos_bol + 1;
  end_line = endpos.Lexing.pos_lnum;
  end_col = endpos.Lexing.pos_cnum - endpos.Lexing.pos_bol + 1;
}

(* Fresh type variable counter for list literal desugaring.
   Each [a, b, c] literal gets its own unique type variable for the
   nil-terminator so that two list literals don't share a type variable
   and accidentally unify their element types. *)
let list_var_counter = ref 0
let fresh_list_var () =
  let n = !list_var_counter in
  list_var_counter := n + 1;
  Printf.sprintf "$list_%d" n
%}

(* Tokens *)
%token <string> IDENT
%token <int> INT
%token <string> STRING
%token TRUE FALSE
%token LET IN FN TOOL EXEC MATCH OK ERR IF THEN ELSE
%token BRAND COERCION SANITIZER
%token TRUSTED TRUSTED_SOURCE FROM ENV FILE VIA
%token MAP FILTER FOLD TRAVERSE USE
%token TUNIT TBOOL TINT TSTRING TLIST TRESULT TLINEAR
%token PURE READ WRITE NETWORK
%token LEN
%token LENGTH
%token PAT
%token SINK RAW PLAINTEXT FRAGMENT
(* SQL template combinators (SPEC §4.2.7) *)
%token TSQLFRAGMENT
%token SQL_LIT_FRAG SQL_IDENT_FRAG SQL_KEYWORD_FRAG SQL_NUMLIT_FRAG SQL_LIKE_FRAG
%token TEMPLATE_SQL
%token DANGEROUSLY_ASSERT_SINK
%token LPAREN RPAREN LBRACE RBRACE LBRACKET RBRACKET
%token COMMA DOT COLON SEMI EQ ARROW EFFARROW_L EFFARROW_R FATARROW PIPE BANG LANGLE RANGLE
%token PLUS MINUS STAR SLASH EQEQ NEQ LE GE AND OR
%token DOTDOT
%token EOF

(* Pseudo-tokens (never produced by the lexer), used only as %prec
   anchors to make two deliberate shift-preferences explicit instead of
   menhir's default "arbitrarily resolved" shift:
   - BELOW_TOOL < TOOL: at the top level, TOOL always starts a
     `tool name : ty` DECLARATION, never a bare `tool name` reference
     term as the first token of the program body (parenthesize:
     `(tool f) x`).
   - BELOW_LANGLE < LANGLE: after a bare Int/String in a type
     annotation, `<` always opens a REFINEMENT (`Int<0..9>`), never a
     comparison against the annotated term (parenthesize:
     `(x : Int) < y`). *)
%token BELOW_TOOL BELOW_LANGLE

(* Precedence and associativity - lowest to highest *)
%nonassoc BELOW_TOOL
%nonassoc TOOL
%nonassoc BELOW_LANGLE
%left OR
%left AND
%left EQEQ NEQ
%left LANGLE RANGLE LE GE
%left PLUS MINUS
%left STAR SLASH
%left DOT

%start <Syntax.program> program
%start <Syntax.term> term_only
%start <Syntax.ty> ty_only

%%

program:
  | decls = top_decls; body = term; EOF
    {
      list_var_counter := 0;
      let tools, brands, coercions, sanitizers, trusted_sources =
        List.fold_left (fun (ts, bs, cs, ss, tss) d ->
          match d with
          | `Tool t -> (t :: ts, bs, cs, ss, tss)
          | `Brand b -> (ts, b :: bs, cs, ss, tss)
          | `Coercion c -> (ts, bs, c :: cs, ss, tss)
          | `Sanitizer s -> (ts, bs, cs, s :: ss, tss)
          | `TrustedSource t -> (ts, bs, cs, ss, t :: tss))
          ([], [], [], [], []) decls
      in
      { tools = List.rev tools;
        brands = List.rev brands;
        coercions = List.rev coercions;
        sanitizers = List.rev sanitizers;
        trusted_sources = List.rev trusted_sources;
        body }
    }

(* Hand-rolled instead of list(top_decl) so the empty production can
   carry %prec BELOW_TOOL: a TOOL lookahead at declaration position
   prefers shifting into tool_decl (see the pseudo-token comment). *)
top_decls:
  | (* empty *) %prec BELOW_TOOL  { [] }
  | d = top_decl; rest = top_decls { d :: rest }

top_decl:
  | t = tool_decl                 { `Tool t }
  | b = brand_decl                { `Brand b }
  | c = coercion_decl             { `Coercion c }
  | s = sanitizer_decl            { `Sanitizer s }
  | ts = trusted_source_decl      { `TrustedSource ts }

brand_decl:
  | BRAND; name = IDENT; COLON; base = ty; SEMI
    {
      let loc = make_loc $startpos $endpos in
      { brand_name = name; brand_loc = loc; brand_base = base }
    }

coercion_decl:
  | COERCION; name = IDENT; COLON; input = primary_ty;
    EFFARROW_L; effs = eff_list; EFFARROW_R; output = ty; SEMI
    {
      let loc = make_loc $startpos $endpos in
      if not (Effects.equal effs Effects.empty) then
        raise (Parser_helpers.Coercion_not_pure name);
      { coercion_name = name; coercion_loc = loc;
        coercion_input = input; coercion_output = output }
    }

sanitizer_decl:
  | SANITIZER; name = IDENT; COLON; input = primary_ty;
    EFFARROW_L; effs = eff_list; EFFARROW_R; output = ty; SEMI
    {
      let loc = make_loc $startpos $endpos in
      if not (Effects.equal effs Effects.empty) then
        raise (Parser_helpers.Sanitizer_not_pure name);
      { sanitizer_name = name; sanitizer_loc = loc;
        sanitizer_input = input; sanitizer_output = output }
    }

trusted_source_decl:
  | TRUSTED_SOURCE; name = IDENT; COLON; ty = ty;
    FROM; origin = trusted_source_origin;
    via = option(VIA; san = IDENT { san });
    SEMI
    {
      let loc = make_loc $startpos $endpos in
      { trusted_source_name = name;
        trusted_source_loc = loc;
        trusted_source_ty = ty;
        trusted_source_origin = origin;
        trusted_source_via = via }
    }

trusted_source_origin:
  | ENV; var = STRING   { EnvVar var }
  | FILE; path = STRING { FileSource path }

tool_decl:
  | TOOL; name = IDENT; COLON; input = primary_ty; EFFARROW_L; effs = eff_list; EFFARROW_R; output = ty; SEMI
    {
      let loc = make_loc $startpos $endpos in
      {
        tool_name = name;
        tool_loc = loc;
        input_ty = input;
        output_ty = output;
        tool_effect = effs;
      }
    }

(* Effect list without braces - used inside -{...}->
   Pure is NOT an effect; it means the empty set.
   -{Pure}-> and -{}-> both produce Effects.empty.
   Mixing Pure with real effects (e.g., -{Pure, Read}->) is a parse error
   since it's contradictory. *)
eff_list:
  | PURE
    { Effects.empty }
  | effs = separated_list(COMMA, real_eff)
    { Effects.of_list effs }

real_eff:
  | READ    { Effects.Read }
  | WRITE   { Effects.Write }
  | NETWORK { Effects.Network }

term_only:
  | t = term; EOF { list_var_counter := 0; t }

ty_only:
  | t = ty; EOF { t }

term:
  | t = app_term { t }
  | FN; x = IDENT; COLON; ty = ty; FATARROW; body = term
    {
      let loc = make_loc $startpos $endpos in
      Lam (loc, x, ty, body)
    }
  | LET; x = IDENT; EQ; bound = term; IN; body = term
    {
      let loc = make_loc $startpos $endpos in
      Let (loc, x, bound, body)
    }
  | MATCH; scrut = scrutinee_term; LBRACE;
    OK; LPAREN; ok_var = IDENT; RPAREN; FATARROW; ok_branch = match_branch; COMMA;
    ERR; LPAREN; err_var = IDENT; RPAREN; FATARROW; err_branch = match_branch;
    RBRACE
    {
      let loc = make_loc $startpos $endpos in
      Match (loc, scrut, ok_var, ok_branch, err_var, err_branch)
    }
  | USE; resource = app_term; IN; body = term
    {
      let loc = make_loc $startpos $endpos in
      Use (loc, resource, body)
    }
  | IF; cond = app_term; THEN; then_branch = term; ELSE; else_branch = term
    {
      let loc = make_loc $startpos $endpos in
      If (loc, cond, then_branch, else_branch)
    }

(* Match branches - like term but doesn't start with application that could consume the comma/brace *)
match_branch:
  | t = match_branch_app { t }
  | FN; x = IDENT; COLON; ty = ty; FATARROW; body = match_branch
    {
      let loc = make_loc $startpos $endpos in
      Lam (loc, x, ty, body)
    }
  | LET; x = IDENT; EQ; bound = term; IN; body = match_branch
    {
      let loc = make_loc $startpos $endpos in
      Let (loc, x, bound, body)
    }
  | MATCH; scrut = scrutinee_term; LBRACE;
    OK; LPAREN; ok_var = IDENT; RPAREN; FATARROW; ok_b = match_branch; COMMA;
    ERR; LPAREN; err_var = IDENT; RPAREN; FATARROW; err_b = match_branch;
    RBRACE
    {
      let loc = make_loc $startpos $endpos in
      Match (loc, scrut, ok_var, ok_b, err_var, err_b)
    }
  | USE; resource = app_term; IN; body = match_branch
    {
      let loc = make_loc $startpos $endpos in
      Use (loc, resource, body)
    }
  | IF; cond = app_term; THEN; then_branch = match_branch; ELSE; else_branch = match_branch
    {
      let loc = make_loc $startpos $endpos in
      If (loc, cond, then_branch, else_branch)
    }

match_branch_app:
  | t = proj_term { t }
  | EXEC; tool = proj_term; arg = proj_term
    {
      let loc = make_loc $startpos $endpos in
      Exec (loc, tool, arg)
    }
  | MAP; f = proj_term; xs = proj_term
    {
      let loc = make_loc $startpos $endpos in
      Map (loc, f, xs)
    }
  | FILTER; p = proj_term; xs = proj_term
    {
      let loc = make_loc $startpos $endpos in
      Filter (loc, p, xs)
    }
  | FOLD; f = proj_term; init = proj_term; xs = proj_term
    {
      let loc = make_loc $startpos $endpos in
      Fold (loc, f, init, xs)
    }
  | TRAVERSE; f = proj_term; xs = proj_term
    {
      let loc = make_loc $startpos $endpos in
      Traverse (loc, f, xs)
    }
  | OK; t = proj_term
    {
      let loc = make_loc $startpos $endpos in
      Ok (loc, t)
    }
  | ERR; t = proj_term
    {
      let loc = make_loc $startpos $endpos in
      Err (loc, t)
    }
  | SQL_LIT_FRAG; t = proj_term
    { let loc = make_loc $startpos $endpos in
      SqlFrag (loc, Refine.SqlFragmentLiteral, t) }
  | SQL_IDENT_FRAG; t = proj_term
    { let loc = make_loc $startpos $endpos in
      SqlFrag (loc, Refine.SqlFragmentIdentifier, t) }
  | SQL_KEYWORD_FRAG; t = proj_term
    { let loc = make_loc $startpos $endpos in
      SqlFrag (loc, Refine.SqlFragmentKeyword, t) }
  | SQL_NUMLIT_FRAG; t = proj_term
    { let loc = make_loc $startpos $endpos in
      SqlFrag (loc, Refine.SqlFragmentNumericLiteral, t) }
  | SQL_LIKE_FRAG; t = proj_term
    { let loc = make_loc $startpos $endpos in
      SqlFrag (loc, Refine.SqlFragmentLikePattern, t) }
  | TEMPLATE_SQL; tmpl = proj_term; frags = proj_term
    { let loc = make_loc $startpos $endpos in
      TemplateSql (loc, tmpl, frags) }
  | t = dangerously_assert_sink_form { t }
  | f = proj_term; arg = proj_term
    {
      let loc = make_loc $startpos $endpos in
      App (loc, f, arg)
    }

(* scrutinee_term: like app_term but NO general function application (f arg).
   This prevents `match x { ... }` from parsing `x {...}` as an application.
   Use parens for general application as scrutinee: `match (f x) { ... }` *)
scrutinee_term:
  | t = proj_term { t }
  | EXEC; tool = proj_term; arg = proj_term
    {
      let loc = make_loc $startpos $endpos in
      Exec (loc, tool, arg)
    }
  | MAP; f = proj_term; xs = proj_term
    {
      let loc = make_loc $startpos $endpos in
      Map (loc, f, xs)
    }
  | FILTER; p = proj_term; xs = proj_term
    {
      let loc = make_loc $startpos $endpos in
      Filter (loc, p, xs)
    }
  | FOLD; f = proj_term; init = proj_term; xs = proj_term
    {
      let loc = make_loc $startpos $endpos in
      Fold (loc, f, init, xs)
    }
  | TRAVERSE; f = proj_term; xs = proj_term
    {
      let loc = make_loc $startpos $endpos in
      Traverse (loc, f, xs)
    }
  | OK; t = proj_term
    {
      let loc = make_loc $startpos $endpos in
      Ok (loc, t)
    }
  | ERR; t = proj_term
    {
      let loc = make_loc $startpos $endpos in
      Err (loc, t)
    }
  | SQL_LIT_FRAG; t = proj_term
    { let loc = make_loc $startpos $endpos in
      SqlFrag (loc, Refine.SqlFragmentLiteral, t) }
  | SQL_IDENT_FRAG; t = proj_term
    { let loc = make_loc $startpos $endpos in
      SqlFrag (loc, Refine.SqlFragmentIdentifier, t) }
  | SQL_KEYWORD_FRAG; t = proj_term
    { let loc = make_loc $startpos $endpos in
      SqlFrag (loc, Refine.SqlFragmentKeyword, t) }
  | SQL_NUMLIT_FRAG; t = proj_term
    { let loc = make_loc $startpos $endpos in
      SqlFrag (loc, Refine.SqlFragmentNumericLiteral, t) }
  | SQL_LIKE_FRAG; t = proj_term
    { let loc = make_loc $startpos $endpos in
      SqlFrag (loc, Refine.SqlFragmentLikePattern, t) }
  | TEMPLATE_SQL; tmpl = proj_term; frags = proj_term
    { let loc = make_loc $startpos $endpos in
      TemplateSql (loc, tmpl, frags) }
  | t = dangerously_assert_sink_form { t }

app_term:
  | t = scrutinee_term { t }
  | f = proj_term; arg = proj_term
    {
      let loc = make_loc $startpos $endpos in
      App (loc, f, arg)
    }

proj_term:
  | t = atom_term { t }
  | t = proj_term; DOT; field = IDENT
    {
      let loc = make_loc $startpos $endpos in
      Proj (loc, t, field)
    }
  (* Arithmetic operators *)
  | t1 = proj_term; PLUS; t2 = proj_term
    {
      let loc = make_loc $startpos $endpos in
      BinOp (loc, t1, Add, t2)
    }
  | t1 = proj_term; MINUS; t2 = proj_term
    {
      let loc = make_loc $startpos $endpos in
      BinOp (loc, t1, Sub, t2)
    }
  | t1 = proj_term; STAR; t2 = proj_term
    {
      let loc = make_loc $startpos $endpos in
      BinOp (loc, t1, Mul, t2)
    }
  | t1 = proj_term; SLASH; t2 = proj_term
    {
      let loc = make_loc $startpos $endpos in
      BinOp (loc, t1, Div, t2)
    }
  (* Comparison operators *)
  | t1 = proj_term; EQEQ; t2 = proj_term
    {
      let loc = make_loc $startpos $endpos in
      BinOp (loc, t1, Eq, t2)
    }
  | t1 = proj_term; NEQ; t2 = proj_term
    {
      let loc = make_loc $startpos $endpos in
      BinOp (loc, t1, Neq, t2)
    }
  | t1 = proj_term; LANGLE; t2 = proj_term
    {
      let loc = make_loc $startpos $endpos in
      BinOp (loc, t1, Lt, t2)
    }
  | t1 = proj_term; RANGLE; t2 = proj_term
    {
      let loc = make_loc $startpos $endpos in
      BinOp (loc, t1, Gt, t2)
    }
  | t1 = proj_term; LE; t2 = proj_term
    {
      let loc = make_loc $startpos $endpos in
      BinOp (loc, t1, Le, t2)
    }
  | t1 = proj_term; GE; t2 = proj_term
    {
      let loc = make_loc $startpos $endpos in
      BinOp (loc, t1, Ge, t2)
    }
  (* Logical operators *)
  | t1 = proj_term; AND; t2 = proj_term
    {
      let loc = make_loc $startpos $endpos in
      BinOp (loc, t1, And, t2)
    }
  | t1 = proj_term; OR; t2 = proj_term
    {
      let loc = make_loc $startpos $endpos in
      BinOp (loc, t1, Or, t2)
    }

atom_term:
  | LPAREN; RPAREN
    {
      let loc = make_loc $startpos $endpos in
      Unit loc
    }
  | TRUE
    {
      let loc = make_loc $startpos $endpos in
      Bool (loc, true)
    }
  | FALSE
    {
      let loc = make_loc $startpos $endpos in
      Bool (loc, false)
    }
  | n = INT
    {
      let loc = make_loc $startpos $endpos in
      Int (loc, n)
    }
  (* Unary minus on an integer literal. Because application is
     juxtaposition (`f x`), `a - 1` is genuinely ambiguous (App(a, -1)
     vs Sub(a, 1)), so this rule introduces menhir's reduce/reduce
     conflicts in one state (after `proj_term MINUS INT`): reduce
     `atom_term -> INT` (binary subtraction) vs reduce
     `atom_term -> MINUS INT` (negative-literal argument).  Menhir
     resolves reduce/reduce in favor of the production declared FIRST,
     and `atom_term -> INT` above precedes this rule, so `a - 1` is
     subtraction (the Haskell convention).  INVARIANT: keep this
     production declared AFTER the bare-INT production, or `a - 1`
     silently becomes an application.  At start-of-term positions
     (`let x = -1 in ...`, `{n = -1}`, match-arm RHS) no proj_term
     precedes the MINUS and the unary rule applies.  To pass a negative
     literal as a function argument, parenthesize: `f (-1)`.  Pinned by
     the "parser disambiguation" cases in test_typing.ml. *)
  | MINUS; n = INT
    {
      let loc = make_loc $startpos $endpos in
      Int (loc, -n)
    }
  | s = STRING
    {
      let loc = make_loc $startpos $endpos in
      String (loc, s)
    }
  | x = IDENT
    {
      let loc = make_loc $startpos $endpos in
      Var (loc, x)
    }
  | TOOL; name = IDENT
    {
      let loc = make_loc $startpos $endpos in
      Tool (loc, name)
    }
  (* Trusted compile-time literal (SPEC §4.2.6).
     [trusted "..." : String<sink=S[P]>] introduces a sanitized fragment
     from a string constant. The deployer asserts the literal satisfies
     the declared sink-tagged type; audit-listed for review. *)
  | TRUSTED; s = STRING; COLON; ty = ty
    {
      let loc = make_loc $startpos $endpos in
      Trusted (loc, s, ty)
    }
  | LBRACE; fields = separated_list(COMMA, record_field); RBRACE
    {
      let loc = make_loc $startpos $endpos in
      Record (loc, fields)
    }
  | LBRACKET; RBRACKET; COLON; ty = ty
    {
      let loc = make_loc $startpos $endpos in
      Nil (loc, ty)
    }
  | LBRACKET; head = term; PIPE; tail = term; RBRACKET
    {
      let loc = make_loc $startpos $endpos in
      Cons (loc, head, tail)
    }
  | LBRACKET; elems = separated_nonempty_list(COMMA, term); RBRACKET
    {
      let loc = make_loc $startpos $endpos in
      (* Desugar [a, b, c] to [a | [b | [c | []:T]]]
         Each list literal gets a fresh type variable for its nil-terminator
         so that distinct lists don't accidentally share element types. *)
      let nil_ty = TVar (fresh_list_var ()) in
      let rec build_list = function
        | [x] -> Cons (loc, x, Nil (loc, nil_ty))
        | x :: rest -> Cons (loc, x, build_list rest)
        | [] -> Nil (loc, nil_ty)  (* unreachable: nonempty_list *)
      in
      build_list elems
    }
  | LPAREN; t = term; RPAREN { t }
  (* [length(t)] yields [Int<0..>] for [t : String] or [t : List T].
     SPEC §4.5.5: introduced primarily to anchor the [length(x) op k]
     leaf form of the narrowable predicate grammar; usable as an
     ordinary expression too. *)
  | LENGTH; LPAREN; t = term; RPAREN
    {
      let loc = make_loc $startpos $endpos in
      Length (loc, t)
    }

record_field:
  | name = IDENT; EQ; value = term { (name, value) }

(* Types *)
ty:
  | t = arrow_ty { t }

arrow_ty:
  | t1 = primary_ty; ARROW; t2 = arrow_ty
    { TArrow (t1, Effects.empty, t2) }
  | t1 = primary_ty; EFFARROW_L; eff = eff_list; EFFARROW_R; t2 = arrow_ty
    { TArrow (t1, eff, t2) }
  | t = primary_ty { t }

primary_ty:
  | t = atom_ty { t }
  | TLIST; t = atom_ty
    { TList t }
  | TRESULT; LANGLE; ok = ty; COMMA; err = ty; RANGLE
    { TResult (ok, err) }
  | TLINEAR; t = atom_ty
    { TLinear t }
  | BANG; t = atom_ty
    { TLinear t }

atom_ty:
  | TUNIT { TUnit }
  | TBOOL { TBool }
  (* %prec BELOW_LANGLE: a `<` after a bare Int/String opens a
     refinement, never a comparison (see the pseudo-token comment). *)
  | TINT %prec BELOW_LANGLE { TInt }
  | TSTRING %prec BELOW_LANGLE { TString }
  | TSQLFRAGMENT { TSqlFragment }
  (* Enum-refined String / Int (SPEC §4.2.1).
     Surface syntax: String<{"OPEN","CLOSED"}> or Int<{1,2,3}>.
     The refinement subsumes a missing top: the lexer / parser does not
     require the empty-set form. *)
  | TSTRING; LANGLE; r = enum_str_set; RANGLE
    {
      let r = Refine.of_enum_str (Refine.StringSet.of_list r) in
      with_refinement TString r
    }
  | TINT; LANGLE; r = enum_int_set; RANGLE
    {
      let r = Refine.of_enum_int (Refine.IntSet.of_list r) in
      with_refinement TInt r
    }
  (* Range-refined Int (SPEC §4.2.2). Surface syntax:
       Int<a..b>     closed interval
       Int<a..>      lower bound only
       Int<..b>      upper bound only
     An ill-formed empty interval [a..b] with [a > b] is rejected at parse
     time as a likely typo; the empty range bottom can still arise as the
     meet of two non-overlapping ranges during type checking, but never
     from a hand-written annotation. *)
  | TINT; LANGLE; r = range_refinement; RANGLE
    {
      let r = Refine.canonicalize_range r in
      if Refine.is_range_bot r then
        raise Parser_helpers.Empty_range;
      with_refinement TInt (Refine.of_range r)
    }
  (* Brand-refined types (SPEC §4.2.5): τ<:b>. The brand declaration
     itself happens at top-level via `brand b : τ;`. The type annotation
     here is just the surface form `String<:UserId>`. *)
  | TSTRING; LANGLE; COLON; brand = IDENT; RANGLE
    {
      with_refinement TString (Refine.of_brand brand)
    }
  | TINT; LANGLE; COLON; brand = IDENT; RANGLE
    {
      with_refinement TInt (Refine.of_brand brand)
    }
  (* Taint-refined String (SPEC §4.2.6): String<raw>, String<plaintext>,
     String<sink=S>, String<sink=S[P]>, String<sink=S[Fragment(P)]>. *)
  | TSTRING; LANGLE; RAW; RANGLE
    {
      with_refinement TString (Refine.of_taint Refine.Raw)
    }
  | TSTRING; LANGLE; PLAINTEXT; RANGLE
    {
      with_refinement TString (Refine.of_taint Refine.Plaintext)
    }
  | TSTRING; LANGLE; t = sink_taint; RANGLE
    {
      with_refinement TString (Refine.of_taint t)
    }
  (* Pattern-refined String (SPEC §4.2.4): String<pat=NAME> from the
     frozen named library. Unknown names are parser-rejected. *)
  | TSTRING; LANGLE; PAT; EQ; name = IDENT; RANGLE
    {
      match Refine.pattern_of_name name with
      | Some p -> with_refinement TString (Refine.of_pattern p)
      | None -> raise (Parser_helpers.Unknown_pattern name)
    }
  (* Length-refined String (SPEC §4.2.3): String<len R> with R a Range
     over non-negative ints. Negative bounds are parser-rejected. *)
  | TSTRING; LANGLE; LEN; r = range_refinement; RANGLE
    {
      let r = Refine.canonicalize_range r in
      if Refine.is_range_bot r then raise Parser_helpers.Empty_range;
      (match r.lo with
       | Refine.Bounded n when n < 0 -> raise Parser_helpers.Negative_length
       | _ -> ());
      with_refinement TString (Refine.of_length r)
    }
  (* Length-refined List (SPEC §4.2.3): List<len R, T> *)
  | TLIST; LANGLE; LEN; r = range_refinement; COMMA; t = ty; RANGLE
    {
      let r = Refine.canonicalize_range r in
      if Refine.is_range_bot r then raise Parser_helpers.Empty_range;
      (match r.lo with
       | Refine.Bounded n when n < 0 -> raise Parser_helpers.Negative_length
       | _ -> ());
      with_refinement (TList t) (Refine.of_length r)
    }
  | LBRACE; fields = separated_list(COMMA, ty_field); RBRACE
    {
      let row = List.fold_right
        (fun (name, ty) acc -> RExtend (name, ty, acc))
        fields REmpty
      in
      TRecord row
    }
  | name = IDENT { TVar name }
  | LPAREN; t = ty; RPAREN { t }

(* Enum membership lists. Non-empty lists; empty enums are well-formed
   semantically but parser-rejected as ergonomically suspicious: they would
   produce uninhabited types that the typer flags via ex-falso. *)
enum_str_set:
  | LBRACE; xs = separated_nonempty_list(COMMA, STRING); RBRACE { xs }

enum_int_set:
  | LBRACE; xs = separated_nonempty_list(COMMA, signed_int); RBRACE { xs }

signed_int:
  | n = INT          { n }
  | MINUS; n = INT   { - n }

(* Range refinement: closed intervals only, with optional lo/hi. Open and
   half-open surface forms are reduced here to closed endpoints (NegInf/PosInf
   for the unbounded side). *)
range_refinement:
  | lo = signed_int; DOTDOT; hi = signed_int
    { Refine.{ lo = Bounded lo; hi = Bounded hi } }
  | lo = signed_int; DOTDOT
    { Refine.{ lo = Bounded lo; hi = PosInf } }
  | DOTDOT; hi = signed_int
    { Refine.{ lo = NegInf; hi = Bounded hi } }

(* Sink taint label parsing.
   Forms:
     sink=NAME             (bare; only valid for sinks with a Final position;
                            currently SQL only)
     sink=NAME[POS]        (e.g. Shell[DoubleQuoted], HTML[Body])
     sink=NAME[Fragment(P)] (e.g. SQL[Fragment(Literal)]) *)
(* SPEC §4.2.6 dangerously_assert_sink. The form is:
     dangerously_assert_sink ( <expr> , S[P] , <STRING_LIT> , <STRING_LIT> )
   The justification and reviewer are STRING tokens; non-literals
   (variables, expressions) are syntactically rejected because the rule
   only accepts the [STRING] terminal. The position must be explicit and
   must NOT be Template or Final (parse-time check). *)
dangerously_assert_sink_form:
  | DANGEROUSLY_ASSERT_SINK; LPAREN;
    v = term; COMMA; t = sink_position_target; COMMA;
    j = STRING; COMMA; r = STRING; RPAREN
    {
      let loc = make_loc $startpos $endpos in
      match t with
      | Refine.Sink (s, p) ->
        if Refine.is_template_position p then
          raise (Parser_helpers.Invalid_assert_sink_position
                   (Printf.sprintf "%s[Template]" s))
        else if Refine.is_final_position p then
          raise (Parser_helpers.Invalid_assert_sink_position
                   (Printf.sprintf "%s[Final]" s))
        else
          (* All other positions accepted: Fragment positions, Body,
             Scheme, ArgV/NoPosition, etc. SPEC §4.2.6 line 300:
             bare-S is rejected to prevent accidental promotion to
             Final, but [resolve_sink_position] only yields
             NoPosition for sinks whose grammar genuinely lacks
             position (ArgV); for SQL and friends, omitting the
             bracket elaborates to Final and is rejected above. *)
          DangerouslyAssertSink {
            loc; value = v; sink_name = s; position = p;
            justification = j; reviewer = r;
          }
      | _ ->
        raise (Parser_helpers.Invalid_assert_sink_position
                 "non-sink target type")
    }

sink_taint:
  | SINK; EQ; t = sink_position_target { t }

(* The bare sink+position content used at [<sink=...>] annotation sites
   AND as the assertion-target type in [dangerously_assert_sink]. The
   form is one of [NAME], [NAME[Position]], or [NAME[Fragment(Position)]]. *)
sink_position_target:
  | name = IDENT
    {
      let pos = Parser_helpers.resolve_sink_position name None None in
      Refine.Sink (name, pos)
    }
  | name = IDENT; LBRACKET; pos = IDENT; RBRACKET
    {
      let p = Parser_helpers.resolve_sink_position name (Some pos) None in
      Refine.Sink (name, p)
    }
  | name = IDENT; LBRACKET;
    FRAGMENT; LPAREN; pos = IDENT; RPAREN; RBRACKET
    {
      let p = Parser_helpers.resolve_sink_position name (Some "Fragment") (Some pos) in
      Refine.Sink (name, p)
    }

ty_field:
  | name = IDENT; COLON; ty = ty { (name, ty) }
