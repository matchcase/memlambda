# λ-RTool: Refinement-Typed Synthesis Target for Programmatic Tool Calling

<skill>
name: lambda-rtool
description: Generate and repair λ-RTool programs for tool calling. The checker compares refinements and taint labels with declared signatures. The evaluator also checks values at runtime tool boundaries. Follow the agent execution policy below.
user-invocable: true
</skill>

## How to use this skill

You are the synthesizer. The loop is:

1. **Write** a λ-RTool program (`.ltool`) using the grammar below.
2. **Typecheck** it: `lambda_rtool --json --typecheck program.ltool`.
3. **Read** the JSON. On `{"ok":true,...}`, inspect the result type and effects. Execution also requires passing the audit gate. On `{"ok":false,"errors":[...]}`, each error string names a location and a cause.
4. **Repair** using the [Common type errors and how to repair them](#11-common-type-errors-and-how-to-repair-them) table, which maps real error messages to concrete edits. Repeat.

**Agent execution policy.** Use only the declarations supplied by the host.
The [Python executor](../agent/executor.py) rejects inline `trusted` literals,
`dangerously_assert_sink` and brand-to-brand coercions, even in programs
that typecheck. Do not generate these forms. For SQL, use the host's
declared template or query builder (§9). Never invent a trust declaration.

---

## 1. Program structure

A program is: zero or more **top-level declarations** (each ending in `;`), followed by exactly one **body term**. The body is the value the program computes; **it may not be a `Result`** (see §6).

```
// Declarations (each terminated by a semicolon):
tool       <name> : <InputType> -{<Effects>}-> <OutputType>;
brand      <Name> : <BaseType>;
coercion   <name> : <Input> -{Pure}-> <Output>;
sanitizer  <name> : <Input> -{Pure}-> Result<<Output>, <ErrEnum>>;
trusted_source <name> : <Type> from env "VAR";
trusted_source <name> : <Type> from env "VAR" via <sanitizer>;

// Body (exactly one term, not a Result):
<term>
```

### Effects

Effects annotate the arrow: `-{Read}->`, `-{Write}->`, `-{Network}->`, or `-{Pure}->` (empty set). Combine real effects with commas: `-{Read, Network}->`. `Pure` is the empty set and **cannot** be mixed with real effects (`-{Pure, Read}->` is a parse error).

### Comments

`//` to end of line, or `(* ... *)` block comments.

---

## 2. Terms (the body language)

```
// Literals
()                       Unit
true  false              Bool
42   -7                  Int   (unary minus only on a literal; for an argument write (-7))
"text"                   String   (a literal types as String<{"text"}, len N..N>)
[1, 2, 3]                List literal
[]: Int                  empty list (annotation is the ELEMENT type, not List Int)
[h | t]                  cons
{name = "A", age = 30}   record
r.field                  projection

// Binding and functions
let x = e in body
fn x: Type => body       (parameter type is REQUIRED)
f arg                    application (juxtaposition; NOT f(arg))

// Control
if c then e1 else e2
match scrut { Ok(x) => e1, Err(e) => e2 }   // the ONLY match form

// Tool call (ALWAYS returns a Result)
exec tool <name> <arg>

// Iteration combinators (no while, no recursion)
map f xs                 // f must be Pure
filter p xs              // p must be Pure
fold f init xs           // f must be Pure
traverse f xs            // f MAY be effectful; the only effectful iterator

// Arithmetic / comparison / logic (on proj-level terms)
+ - * /                  // there is NO mod operator
== != < > <= >=
&& ||

// SQL mediation (see §9)
sql_lit_frag e | sql_ident_frag e | sql_keyword_frag e
sql_numlit_frag e | sql_like_frag e
template_sql tmpl frags
length(e)                // String/List length as Int<0..>
```

**Application is curried juxtaposition.** Write `escape_sql name` and `f a b`, never `f(a, b)`. Parentheses only group: `escape_sql(name)` happens to parse (it is `escape_sql` applied to the grouped term `(name)`), but `f(a, b)` is a **parse error** because there is no tuple-argument call form. Multi-argument tools take a single record: `exec tool send {to = x, body = y}`.

**`match` is the only eliminator and it only binds variables.** You cannot match on literal payloads (`Err("InvalidInput") => ...` is a parse error). Bind the variable and compare inside the branch if needed.

**Reserved words cannot be variable names.** Among others: `raw`, `plaintext`, `len`, `pat`, `sink`, `from`, `env`, `file`, `via`, `use`, `map`, `filter`, `fold`, `traverse`, `trusted`, `brand`, `coercion`, `sanitizer`. Naming a binder `raw` produces a confusing parse error far from the real site; use `user_input`, `value`, etc.

### Combinator callbacks must be Pure; use `traverse` for effects

`map`/`filter`/`fold` callbacks may not call `exec`. To run a tool per element, use `traverse` (it collects into `Result<List ..., E>` and short-circuits on the first `Err`), then reduce the collected list with a pure `fold`.

```
tool query: String -{Read}-> {revenue: Int};

let regions = ["West", "East", "Central"] in
match traverse (fn r: String => exec tool query r) regions {
  Ok(rows) => fold (fn acc: Int => fn r: {revenue: Int} => acc + r.revenue) 0 rows,
  Err(_)   => 0 - 1
}
```
Verified: `{"ok":true,"type":"Int","effects":["Read"]}`.

---

## 3. Types

```
Unit  Bool  Int  String          primitives
{f1: T1, f2: T2}                  record (row type)
List T                            list (type position always uses `List T`)
Result<Ok, Err>                   fallible result
!T   (or Linear T)                linear: must be used exactly once
T1 -{Effects}-> T2                function with effect annotation
SqlFragment                       opaque tagged value produced by sql_*_frag
```

A **refined** type is a base type immediately followed by **exactly one** `<...>` refinement. There is **no comma-conjunction**: `String<pat=UUID, :UserId>` is a parse error, and chaining like `String<sink=SQL[Final]><len 1..2048>` is also a parse error. A given type annotation carries one kind only. (This is the single most common synthesis mistake; see §8 on the consequences for Brand × Taint.)

---

## 4. The six refinement kinds

Refinement subtyping is **componentwise** and decidable in pure OCaml (no SMT). A tighter refinement is a subtype of a looser one; a value flows into a parameter only if its type is a subtype of the parameter's type.

### 4.1 Enum: finite literal set

- **Syntax:** `String<{"A","B"}>` or `Int<{1,2,3}>` (negative ints allowed). The set must be non-empty. You write members in any order; the typechecker **normalizes enum sets (alphabetical for strings, ascending for ints)** when it prints them, so an error may show `String<{"CLOSED","OPEN"}>` even though you wrote `<{"OPEN","CLOSED"}>`. Match error strings on the *member set*, not the order.
- **Subtyping:** set inclusion. A literal `"OPEN"` (typed `String<{"OPEN"}>`) is a subtype of `String<{"OPEN","CLOSED"}>`.
- **Models:** API enums, status fields, HTTP methods.

```
tool set_status: {status: String<{"OPEN","CLOSED"}>} -{Write}-> Unit;
match exec tool set_status {status = "OPEN"} { Ok(_) => 0, Err(_) => 1 }
```
Verified ok. Passing `status = "closed"` is **ill-typed**:
```
Refinement mismatch at line N: String<{"closed"}, len 6..6> is not a subtype of String<{"CLOSED","OPEN"}>
```

### 4.2 Range: bounded integer interval

- **Syntax:** `Int<a..b>` (closed), `Int<a..>` (lower only), `Int<..b>` (upper only). `a > b` is rejected at parse time as an empty interval.
- **Subtyping:** `Int<a1..b1> ≤ Int<a2..b2>` iff `a2 ≤ a1 ∧ b1 ≤ b2`.
- **Models:** pagination limits, JSON-Schema `minimum`/`maximum`.

```
tool paginate: {limit: Int<1..100>} -{Read}-> {n: Int};
match exec tool paginate {limit = 50} { Ok(_) => 0, Err(_) => 1 }
```
Verified ok. `limit = 10000` is **ill-typed**:
```
Refinement mismatch at line N: Int<{10000}, 10000..10000> is not a subtype of Int<1..100>
```

### 4.3 Length: sized String / List

- **Syntax:** `String<len a..b>` and `List<len a..b, T>` (note the element type inside, comma-separated). Bounds must be non-negative. There is no `len≥`/`len≤` form; use a Range (`len 1..`, `len ..100`).
- **Subtyping:** Range subtyping on the length component.
- **Models:** non-empty strings/lists, max-size fan-out.

```
tool notify: {recipients: List<len 1..25, String>, body: String<len 1..500>}
  -{Network}-> {sent: Int<0..25>};
0
```
Verified ok (declaration; note this program uses **no** taint, so the plain `String` element type is fine; see §8). An empty string flowing into `String<len 1..200>` is **ill-typed**:
```
Refinement mismatch at line N: String<{""}, len 0..0> is not a subtype of String<len 1..200>
```

### 4.4 Pattern: named regex from a frozen library

- **Syntax:** `String<pat=NAME>`. **NAME must be one of the frozen library** (unknown names are a parse error): `UUID, ISO8601, Email, URL, URLPath, IPv4, IPv6, IntegerString, DecimalString, Base64, Base64URL, Hex, Slug, Identifier, SafeFilename, MIMEType, LanguageTag, CountryCode, CurrencyCode, JWT`.
- **NOTE on syntax:** the pattern form is `String<pat=Email>`. The `<:Email>` form is **Brand** syntax, not Pattern.
- **SR-1 behaviour.** The checker recognises the pattern name but allows a string argument without proving membership. The evaluator checks tool inputs before dispatch and successful outputs before returning them. This includes literal inputs. A mismatch stops evaluation with `PatternViolation` at the host level. The program’s `Err` arm cannot handle it. See the [SR-1 contract](../docs/SR1_CONTRACT.md).
- **Models:** UUIDs, e-mail, currency codes (schema `pattern:` constraints).

```
tool delete_user: {id: String<pat=UUID>} -{Write}-> Unit;
0
```
Verified ok. `String<pat=Emale>` (typo) is **ill-typed at parse**:
```
Unknown Pattern name 'Emale' ... (must be one of the frozen library: UUID, ISO8601, Email, ...)
```

### 4.5 Brand: nominal phantom tag

- **Syntax:** declare with `brand UserId : String;`, annotate with `String<:UserId>`.
- **Subtyping:** **nominal disjointness.** `String<:UserId>` is NOT a subtype of `String`, and not of `String<:OrderId>`. This is what prevents argument confusion.
- **Construction.** Use a host-declared coercion with a nontrivial input refinement or an appropriately declared tool output. The host must review the implementation. A Pattern annotation on a coercion alone does not perform runtime validation.

```
brand UserId : String;
brand OrderId : String;
coercion mint_user  : String<pat=UUID> -{Pure}-> String<:UserId>;
coercion mint_order : String<pat=Slug> -{Pure}-> String<:OrderId>;
tool fetch_profile: {user: String<:UserId>} -{Read}-> {name: String};

let uid = mint_user "550e8400-e29b-41d4-a716-446655440000" in
match exec tool fetch_profile {user = uid} { Ok(p) => p.name, Err(e) => e }
```
Verified ok. Passing an `OrderId` where a `UserId` is expected is **ill-typed**:
```
Refinement mismatch at line N: String<:OrderId> is not a subtype of String<:UserId>
```
A `coercion` from an unrefined `String` is rejected:
```
Coercion 'bad' at line N has trivial input refinement (must constrain via at least one
non-top, non-bottom component of kind {Pattern, Enum, Range, Length, Brand}; SPEC §4.2.5)
```
Coercions must be `Pure`; `coercion bad: String<pat=UUID> -{Read}-> String<:UserId>;` is rejected:
```
Coercion 'bad' ... must be Pure (SPEC §4.2.5: brand-introducing coercions are pure by construction)
```

### 4.6 Taint: declared sink positions

- **Syntax (on a String):** `String<raw>`, `String<plaintext>`, `String<sink=SQL>` (elaborates to `SQL[Final]` on a tool parameter), `String<sink=SQL[Fragment(Literal)]>`, `String<sink=Shell[DoubleQuoted]>`, `String<sink=HTML[Body]>`, `String<sink=URL[Scheme]>`, `String<sink=Path[Component]>`, `String<sink=ArgV>`, etc.
- **Built-in sinks only:** `SQL`, `Shell`, `ArgV`, `HTML`, `URL`, `Path`. There is **no `sink NAME { ... }` declaration** form; that does not parse.
- **Semantics.** `raw` marks untrusted input. `plaintext` marks text that the host declares outside a mediated sink. The checker rejects passing either directly to a `String<sink=SQL[Final]>` parameter. The host must review declarations and implement the declared quoting and template contracts (§9).

**The forcing function (opt-in is program-wide):** A taint annotation anywhere in the program (any `<raw>`/`<plaintext>`/`<sink=...>` on any tool, brand, coercion, sanitizer, trusted_source, or in the body) puts the **entire program into taint mode**. In taint mode, **every** `String`-typed tool parameter must carry a taint annotation, or you get:
```
Tool 'f' parameter 'x' at line N is String-typed but lacks a taint annotation. Every String
parameter on a tool must carry one of <sink=S>, <raw>, or <plaintext> (SPEC §4.2.6). ...
```
If the program uses **no** taint annotations at all, plain `String` parameters (and enum/range/length/pattern/brand-refined String parameters) are fine. See §8 for the all-or-nothing consequence and the Brand × Taint conflict.

---

## 5. Arithmetic and overflow lifting

λ-RTool uses 63-bit wrapping `int`. Range refinements are tracked through `+ - * /`. The result type depends on the operands:

- **Both unrefined `Int`** → plain `Int`. `fn x: Int => fn y: Int => x + y` has type `Int -> Int -> Int`.
- **Range-refined operands whose mathematical hull fits in `[min_int, max_int]`** → a sharpened `Int<lo..hi>`. `fn x: Int<0..100> => fn y: Int<0..100> => x + y` has type `... -> Int<0..200>`.
- **Range-refined operands whose hull might overflow** → the result is **lifted to `Result<Int<...>, String<{"Overflow"}>>`** and you **must match it**. `fn x: Int<0..> => fn y: Int<0..> => x + y` has type `... -> Result<Int<0..∞>, String<{"Overflow"}>>`.

So when you add/multiply unbounded or wide ranges, handle the overflow Result:

```
fn x: Int<0..> => fn y: Int<0..> =>
  match (x + y) { Ok(sum) => sum, Err(_) => 0 }
```
Verified: result type `Int<0..∞> -{}-> Int<0..∞> -{}-> Int<0..∞>` (the typechecker prints function arrows with their effect set, here the empty `-{}->`). Without the `match`, the same expression has type `Int<0..∞> -{}-> Int<0..∞> -{}-> Result<Int<0..∞>, String<{"Overflow"}>>`, the lifted `Result` you must handle. (Division never overflows, so `/` stays a plain refined `Int`; there is no `mod`.)

> **Build note.** The evaluator's overflow runtime behavior is being finalized in a parallel change: when the type was lifted to `Result<Int, String<{"Overflow"}>>`, a genuine overflow at runtime returns `Err("Overflow")` and a non-overflowing computation returns `Ok(n)`. Write your `match` exactly as above; the static type already requires it.

---

## 6. The non-Result body rule and the match discipline

The program body's type **may not be a `Result`**; a top-level `Result` is rejected as "Unhandled Result". Every `exec`, every `sanitizer` call returning a Result, and every overflow-lifted arithmetic must be resolved with `match` down to a non-Result value (`Int`, `String`, `Unit`, a record, a list, …).

Ill-typed (top-level Result):
```
tool f: Unit -{Read}-> Int;
exec tool f ()
```
```
Unhandled Result type Result<Int, String> at line N - must pattern match
```
Fix: wrap in `match`:
```
tool f: Unit -{Read}-> Int;
match exec tool f () { Ok(n) => n, Err(_) => 0 - 1 }
```

When one tool call gates a second, nest `match` explicitly; there is no `?` operator and no auto-bind:

```
tool get_file_info: String -{Read}-> {size: Int};
tool read_full:     String -{Read}-> String;
tool read_summary:  String -{Read}-> String;

match exec tool get_file_info "report.txt" {
  Ok(info) =>
    match (if info.size < 10000
           then exec tool read_full "report.txt"
           else exec tool read_summary "report.txt") {
      Ok(content) => content,
      Err(_)      => ""
    },
  Err(_) => ""
}
```
(The inner `if` returns a `Result` because both branches `exec`; a second `match` resolves it.)

---

## 7. Subtyping / narrowing an author needs

- **Width subtyping on refinements:** a value of a tighter refined type flows into a looser parameter. A literal `"OPEN"` flows into `String<{"OPEN","CLOSED"}>`; `Int<1..10>` flows into `Int<0..100>`; `List<len 1..3, T>` flows into `List<len 0..100, T>`.
- **`if` narrows by equality on enums and by Range on `length`/comparisons.** In `if s.state == "OPEN" then ... else ...`, the then-branch sees `s.state` narrowed toward the singleton `{"OPEN"}`, so it may call a tool whose parameter is `String<{"OPEN"}>`:

```
tool get_status: {order_id: String} -{Read}-> {state: String<{"OPEN","SHIPPED","CLOSED"}>};
tool transition: {order_id: String, current: String<{"OPEN"}>} -{Write}-> {state: String<{"SHIPPED","CLOSED"}>};
match exec tool get_status {order_id = "ord-42"} {
  Ok(s) =>
    if s.state == "OPEN"
    then match exec tool transition {order_id = "ord-42", current = "OPEN"} { Ok(t) => t.state, Err(e) => e }
    else s.state,
  Err(e) => e
}
```
Verified ok.

- **A bare string literal is enum+length refined, NOT plaintext/raw.** `"hello"` has type `String<{"hello"}, len 5..5>`, which is **not** a subtype of `String<plaintext>` or `String<raw>` (those are nominal taint labels). You therefore **cannot** pass a string literal into a `<plaintext>` or `<raw>` parameter directly:
```
Refinement mismatch at line N: String<{"hello"}, len 5..5> is not a subtype of String<plaintext>
```
  Such values arrive from **tool outputs** typed `<raw>`/`<plaintext>`, or from `trusted_source` declarations, not from inline literals. (Plan accordingly: feed user data through a tool that returns `String<raw>`.)

---

## 8. Brand × Taint: the conflict you must design around

Because each `<...>` carries exactly one refinement and comma-composition does not parse, **a String tool parameter cannot be both branded and taint-annotated.** And the taint annotation requirement is satisfied **only** by an actual taint component; a `String<:UserId>` brand does *not* satisfy it (the checker inspects the taint slot specifically).

Consequence: **in a program that uses taint anywhere, a `String<:UserId>` tool parameter is un-declarable**: it will always be flagged "lacks a taint annotation," and you cannot add the annotation without a parse error. Verified: with a `<sink=...>` tool present, a sibling tool with `{user: String<:UserId>}` fails:
```
Tool 'lookup' parameter 'user' at line N is String-typed but lacks a taint annotation. ...
```

Design rules that follow:
- **Keep branded-ID String parameters and taint/sink parameters in separate programs.** A brand-heavy program should use **no** taint annotations (then brand params are fine). A taint/SQL program should keep its String tool params as `<raw>`/`<plaintext>`/`<sink=...>` and not brand them.
- If you need an ID *and* taint in the same program, either move the brand onto a non-`String` base (`brand UserId : Int;` → `Int<:UserId>` is unaffected by the taint rule) or carry the ID as `String<plaintext>` and lose the nominal disjointness.

This is a structural property of the grammar, not a bug to repair; choose the program shape up front.

---

## 9. Taint tracking and SQL template mediation, end to end

A `String<raw>` argument cannot go directly into a declared
`String<sink=SQL[Final]>` parameter. Use the SQL tools supplied by the host.
The standalone language accepts some inline `trusted` literals, but the
agent rejects them in both mock and real execution.

**Ill-typed (raw straight into the sink; the injection):**
```
tool read_input : Unit -{Read}-> String<raw>;
tool run_query  : {sql: String<sink=SQL[Final]>} -{Read}-> {rows: Int};
match exec tool read_input () {
  Ok(name) => match exec tool run_query {sql = name} { Ok(r) => r.rows, Err(_) => 0 - 1 },
  Err(_)   => 0 - 1
}
```
Verbatim error:
```
Refinement mismatch at line 4, col 48: String<raw> is not a subtype of String<sink=SQL[Final]>
```

**Repair with a host-supplied template.** This program uses the declarations
from the [SQLite demo](../agent/demo_real.py). Use the actual names and
signatures supplied for your task.

```ltool
tool read_input : Unit -{Read}-> String<raw>;
tool order_template : Unit -{Pure}-> String<sink=SQL[Template]>;
tool quote_lit  : String<raw> -{Pure}-> String<sink=SQL[Fragment(Literal)]>;
tool run_query  : {sql: String<sink=SQL[Final]>} -{Read}-> {rows: Int};

match exec tool read_input () {
  Ok(name) =>
    match exec tool quote_lit name {
      Ok(lit) =>
        match exec tool order_template () {
          Ok(tmpl) =>
            match template_sql tmpl [sql_lit_frag lit] {
              Ok(q) =>
                match exec tool run_query {sql = q} {
                  Ok(r) => r.rows,
                  Err(_) => 0 - 1
                },
              Err(_) => 0 - 1
            },
          Err(_) => 0 - 1
        },
      Err(_) => 0 - 1
    },
  Err(_) => 0 - 1
}
```

- `quote_lit` supplies a quoted literal fragment. If the host instead
  declares a sanitizer such as `escape_sql`, use `match (escape_sql name)`
  in place of `match exec tool quote_lit name` and handle both outcomes.
- `order_template` supplies a fixed `SQL[Template]` string with a
  `?:Literal` slot. Wrap the fragment with `sql_lit_frag` to match it.
  The host is responsible for the template and the quoting routine.
- For a template received at runtime, `template_sql` returns a `Result`.
  Match it before calling the sink. Count or position mismatches take
  the `Err` branch. Pass only the `Ok` query to `run_query`.
- If the host provides a query builder returning `SQL[Final]` instead,
  match the builder call and pass its successful output to the sink
  as in the [memd demo](../agent/demo_memd.py). If neither route is
  available, leave the query unexecuted.

---

## 10. A worked multi-tool program (no taint; brands allowed)

This program uses Brand + Pattern + Enum + Range + Length together. It uses **no** taint annotations, so the branded `String<:UserId>` parameter is fine (see §8).

```
brand UserId : String;
coercion mint_user : String<pat=UUID> -{Pure}-> String<:UserId>;

tool lookup   : {user: String<:UserId>} -{Read}-> {tier: String<{"free","pro"}>};
tool paginate : {limit: Int<1..100>}    -{Read}-> {items: List {sku: String}};

let uid = mint_user "550e8400-e29b-41d4-a716-446655440000" in
match exec tool lookup {user = uid} {
  Ok(acct) =>
    let cap = if acct.tier == "pro" then 100 else 25 in
    match exec tool paginate {limit = cap} {
      Ok(page) =>
        fold (fn a: Int => fn _: {sku: String} => a + 1) 0 page.items,
      Err(_) => 0 - 1
    },
  Err(_) => 0 - 1
}
```
Verified: `{"ok":true,"type":"Int","effects":["Read"]}`.

Note: `cap` is `Int<{25,100}>` after the `if`, which is a subtype of `Int<1..100>`, so it flows into `paginate`'s `limit`. The branched IDs are minted only via the pattern-gated coercion.

---

## 11. Common type errors and how to repair them

Each row is a real error string from this build (locations elided as `line N`). Match the prefix; apply the fix.

| Error message (prefix) | Cause | Repair |
|---|---|---|
| `Unhandled Result type ... - must pattern match` | A `Result` reached the body top, a `let` body, or was used as a non-Result value. | Wrap it: `match <expr> { Ok(x) => ..., Err(e) => ... }`. Resolve to a non-Result value. |
| `Refinement mismatch at line N: <actual> is not a subtype of <expected>` | A value's refinement is tighter/incomparable to the parameter's. | Make `actual ≤ expected`. For Enum, use a listed literal. For Range, bring the value into bounds (or widen the parameter if you own the tool). For Length, satisfy the size. For Brand, mint/use the correct brand. For Taint, route through a sanitizer + `template_sql` (§9). |
| `... String<raw> is not a subtype of String<sink=SQL[Final]>` | Raw user input flowed into a SQL sink (the injection). | Use a host-supplied template, match the `template_sql` result and pass the `Ok` query (§9). |
| `... String<{"hello"}, len ...> is not a subtype of String<plaintext>` (or `<raw>`) | You passed a string **literal** into a `<plaintext>`/`<raw>` parameter. | These slots take values from tool outputs / `trusted_source`, not inline literals. Source the value from a tool returning `String<raw>`/`String<plaintext>`. |
| `Tool 'T' parameter 'p' ... is String-typed but lacks a taint annotation` | The program is in taint mode; this String param has no `<raw>`/`<plaintext>`/`<sink=...>`. | Add the right taint annotation. If it must stay branded (`String<:UserId>`), you cannot; restructure per §8 (drop taint from this program, or move the brand to a non-String base). |
| `Field 'f' not found in record type {...}` | Projected a field the row type doesn't declare. | Use a field that exists; check the tool's output type. |
| `Unbound variable 'x'` | Used a name with no binder in scope (or a typo). | Add a `let`/`fn` binder, fix the spelling. Remember `raw`/`len`/`pat`/etc. are reserved and can't be variable names. |
| `Unknown tool 'T'` | `exec tool T` with no `tool T : ...;` declaration. | Declare the tool at top level. |
| `Effect violation at line N: allowed {} but got {Read}` | An effectful `exec` inside a `map`/`filter`/`fold` callback (callbacks must be Pure). | Replace with `traverse` for the effectful pass, then `fold`/`map` purely over the result. |
| `Expected Result type but got <T>` | `match` on a non-Result scrutinee. | Only `match` on `Result` values (`exec`, sanitizer calls, overflow-lifted arithmetic). For other choices use `if`. |
| `Expected record type but got <T>` / `Expected list type` / `Expected function type` | A projection/iteration/application against the wrong shape. | Fix the expression so the head has the expected shape; often a missing `match` left you holding a `Result`. |
| `Linearity violation for 'v' ...: used N times (must be exactly once)` | A `!T` (linear) value used more than once. | Obtain a fresh linear value for each use (e.g. one write token per write). |
| `Unused linear variable(s) ...: v` | A `!T` value was never used. | Consume it exactly once, or drop the linear annotation if it shouldn't be linear. |
| `Coercion 'c' ... has trivial input refinement ...` | A `coercion` input is an unrefined / top / bottom type. | Constrain the input with a non-trivial Pattern/Enum/Range/Length/Brand (e.g. `String<pat=UUID>`). |
| `Coercion 'c' ... must be Pure` / `Sanitizer 's' ... must be Pure` | The declaration carries a real effect. | Use `-{Pure}->`. |
| `Unknown Pattern name 'X' ...` | Pattern name not in the frozen library. | Use a library name from §4.4 (e.g. `UUID`, `Email`, `Slug`). |
| `Invalid sink position 'Final' on trusted literal ...` | Tried to mint `SQL[Final]` with `trusted`. | Remove the inline literal. Use a host template with `template_sql` or a declared query builder (§9). |
| `Parse error at line N, column C` | Grammar violation: most often comma-conjoined or chained refinements, multi-argument `f(a, b)` call syntax (single-arg `f(x)` parses because `(x)` is just a grouped term, but `f(a, b)` does not), literal match payloads (`Err("x") => ...`), `mod`, a `sink {...}` declaration, or a reserved word as a binder. | Use one refinement per `<...>`; application is curried juxtaposition `f a b`; `match` binds variables only; there is no `mod`; sinks are built-in only. |

---

## 12. CLI reference (the synthesis loop drives these)

```bash
# Typecheck only: the primary repair signal. JSON is machine-readable.
lambda_rtool --json --typecheck program.ltool
#   success: {"ok":true,"type":"Int","effects":["Read"]}
#   failure: {"ok":false,"errors":["<msg>", ...]}

# Typecheck + evaluate (mock or real tools needed for exec).
lambda_rtool --json program.ltool                 # default executor
lambda_rtool --json --mocks mocks.json program.ltool
lambda_rtool --json --interactive program.ltool   # JSON tool callbacks over stdin/stdout

# Pipe source from stdin (no file argument).
echo 'let x = 1 + 2 in x' | lambda_rtool --json --typecheck

# Bound evaluation steps.
lambda_rtool --fuel 10000 program.ltool

# Auxiliary subcommands.
lambda_rtool import-openapi spec.json > tools.ltool   # JSON OpenAPI -> tool decls
lambda_rtool audit program.ltool                      # trust-boundary frontier
```

**`--mocks` format**: each tool name maps to an array of responses consumed in order; each response is `{"ok": <value>}` or `{"error": "<msg>"}`:
```json
{
  "get_contacts": [ {"ok": [{"email":"a@x.com","name":"A"},{"email":"b@x.com","name":"B"}]} ],
  "send_email":   [ {"ok": {"sent": true}}, {"error": "connection refused"} ]
}
```
A successful run prints `{"ok":true,"type":...,"effects":[...],"value":<json>}`.

**`--interactive` protocol**: the CLI writes a tool-call request to stdout and blocks for a result on stdin:
```json
{"tool_call": {"tool": "query_db", "argument": {"sql": "..."}}}
```
```json
{"tool_result": {"ok": {"rows": [{"id": 1}]}}}
```

---

## 13. Synthesis checklist

1. Declare every tool with input/output types, effects, and a trailing `;`.
2. Decide **up front** whether the program uses taint. If yes, **every** String tool parameter needs `<raw>`/`<plaintext>`/`<sink=...>`, and you cannot brand a String parameter (§8).
3. Each `<...>` carries **one** refinement; never comma-conjoin or chain.
4. `match` every `Result` (from `exec`, sanitizers, overflow-lifted arithmetic) down to a non-Result body.
5. Use `traverse` for tool calls in a loop; keep `map`/`filter`/`fold` callbacks Pure.
6. Use a host-supplied SQL template or query builder (§9). Never emit inline `trusted` literals or `dangerously_assert_sink`.
7. Typecheck with `--json --typecheck`, read the error, repair from §11, repeat.
