# λ-RTool: Refinement Types for Safe LLM Tool Calling

[![License: LGPL-3.0-or-later](https://img.shields.io/badge/License-LGPL--3.0--or--later-blue.svg)](LICENSE)
[![OCaml >= 5.0](https://img.shields.io/badge/OCaml-%3E%3D%205.0-orange.svg)](https://ocaml.org)
[![Version: 0.2.1](https://img.shields.io/badge/version-0.2.1-green.svg)](https://github.com/matchcase/lambda-rtool/releases)

λ-RTool is a refinement-typed intermediate representation (IR) for LLM
[Programmatic Tool Calling](https://platform.claude.com/docs/en/agents-and-tools/tool-use/programmatic-tool-calling).
It extends [λ-Tool](https://github.com/matchcase/lambda-tool) with six
refinement kinds. The checker compares arguments with declared tool types
before execution. The evaluator checks selected constraints on actual tool
inputs and successful outputs at runtime.

The [SR-1 contract](../docs/SR1_CONTRACT.md) describes the implemented
fragment. See the [claim ledger](../docs/CLAIM_LEDGER.md) for assumptions
and open proofs, [SPEC.md](paper/SPEC.md) for the proposed calculus and
[the λ-Tool paper](paper/main.pdf) for the base language.

## Table of Contents

- [Why Refinements?](#why-refinements)
- [The Six Kinds](#the-six-kinds)
- [Quick Example](#quick-example)
- [Building](#building)
- [Usage](#usage)
- [Testing](#testing)
- [Language Reference](#language-reference)
- [Project Structure](#project-structure)
- [Related Projects](#related-projects)
- [Design Principles](#design-principles)
- [License](#license)

## Why Refinements?

A field typed `Int` can hold 500 even when an API accepts at most 100.
Declaring `Int<1..100>` lets the checker reject the literal 500 at a
call site. A tool that promises a value in that range can still return
500, so the evaluator also checks the returned integer.

| Constraint | Before execution | At the tool boundary |
|---|---|---|
| Range, Enum, Length | Check argument refinements against declared bounds or sets | Check integer ranges, enum membership and string or list lengths |
| Pattern | Recognise the pattern name and allow a string argument | Validate the string against the named pattern |
| Brand | Check nominal compatibility, such as `UserId` versus `OrderId` | The host must establish provenance |
| Taint | Reject a direct flow from `String<raw>` to a declared `SQL[Final]` parameter | The host must supply trustworthy declarations, templates and sanitisers |

## The Six Kinds

SR-1 uses a closed set of refinement kinds. The checker combines constraints
internally, with partial joins for cases such as distinct brands.

| Kind | Surface syntax | Example | Models |
|------|----------------|---------|--------|
| Enum     | `<{"a","b"}>`        | `String<{"GET","POST"}>` | finite literal sets, error codes |
| Range    | `<lo..hi>`           | `Int<0..10000>`           | bounded numerics, JSON Schema `minimum`/`maximum` |
| Length   | `<len lo..hi>` / `<len lo..hi, T>` | `String<len 1..50>`, `List<len 1..10, Int>` | non-empty / sized strings and lists |
| Pattern  | `<pat=NAME>`         | `String<pat=Email>`       | frozen named regex library (UUID, Email, ISO8601, CountryCode, CurrencyCode, …) |
| Brand    | `<:Name>`            | `String<:UserId>`         | nominal phantom types, disjoint by name |
| Taint    | `<raw>` / `<plaintext>` / `<sink=S[P]>` | `String<sink=SQL>` | declared sink positions |

Each `<...>` carries **exactly one** refinement; there is no comma-conjunction
and no chaining (e.g. `String<pat=UUID, :UserId>` and
`String<sink=SQL[Final]><len 1..2048>` are both parse errors). The Pattern
form is `String<pat=Email>`; the `<:Email>` form is *Brand* syntax. The checker
accepts `"bad"` for a `String<pat=UUID>` tool input. At runtime the evaluator
returns `Error (PatternViolation ...)` to its OCaml caller before invoking
the tool. The program’s `Err` arm cannot catch this failure.
The same error applies to a mismatched successful tool output.
See the [SR-1 regression test](test/test_sr1_contract.ml#L118-L136).

Range, Length and Enum mismatches detected at the boundary similarly
produce an evaluator `BoundaryViolation`. The [output tests](test/test_boundary.ml)
exercise these checks with simulated tool responses.

## Quick Example

The [SQLite demo](../agent/demo_real.py) uses a host tool to quote the
customer name and another to supply a fixed template with one `?:Literal`
slot. The Python executor rejects inline `trusted` literals. Here is the
program it runs.

```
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

The checker rejects `{sql = name}` because `name` is raw. With the template
supplied at runtime, `template_sql` checks the fragment count and positions.
A mismatch takes its `Err` branch. This example assumes the host correctly
quotes SQLite literals and supplies the intended template. The checker
cannot establish those properties or sandbox the host.

The [`examples/`](examples) directory ships four refinement showcases (one
per kind family) plus the two base λ-Tool examples:

| File | Demonstrates |
|---|---|
| [`taint_sql.ltool`](examples/taint_sql.ltool) | Taint flow: `String<raw>` → sanitiser → `template_sql` → `String<sink=SQL[Final]>` |
| [`brand_userid.ltool`](examples/brand_userid.ltool) | Brand + Pattern: `mint_user : String<pat=UUID> -{Pure}-> String<:UserId>` |
| [`enum_state.ltool`](examples/enum_state.ltool) | Enum: `if s.state == "OPEN"` narrows the matched branch to a singleton |
| [`range_pagination.ltool`](examples/range_pagination.ltool) | Range + Length: `Int<1..100>` page caps, `List<len 1..25, T>` fan-out |
| `email_workflow.ltool` | Base λ-Tool: `traverse` + `Result` handling |
| `sql_pipeline.ltool` | Base λ-Tool: data pipeline with `match` discipline |

Each typechecks with `lambda_rtool --typecheck examples/<name>.ltool`.

## Building

Requires OCaml 5.x and opam.

```bash
opam install . --deps-only
eval $(opam env)
dune build
dune install            # installs the lambda_rtool CLI on PATH
```

## Usage

```bash
# Type check and evaluate a program
lambda_rtool program.ltool

# Type check only (no execution)
lambda_rtool --typecheck program.ltool

# Structured JSON output (for programmatic hosts)
lambda_rtool --json --typecheck program.ltool

# Pipe source from stdin
echo 'let x = 1 + 2 in x' | lambda_rtool --json

# Execute with pre-recorded mock tools (good for tests / CI)
lambda_rtool --mocks mocks.json program.ltool

# Interactive tool callbacks (JSON over stdin/stdout, one tool call at a time)
lambda_rtool --json --interactive program.ltool

# Translate an OpenAPI 3.x spec (JSON form) to λ-RTool tool declarations
lambda_rtool import-openapi spec.json > tools.ltool

# Audit a program: report sinks, asserter identities, sanitiser routes
lambda_rtool audit program.ltool

# Bound evaluation steps (useful for termination tests)
lambda_rtool --fuel 10000 program.ltool
```

### Mock JSON Format

The `--mocks` flag takes a JSON file with pre-recorded tool responses.
Each tool name maps to an array of responses consumed in order:

```json
{
  "query_db": [
    {"ok": {"rows": [{"id": 1, "name": "Alice"}]}},
    {"ok": {"rows": []}}
  ],
  "send_email": [
    {"ok": {"sent": true}},
    {"error": "connection refused"}
  ]
}
```

### Interactive Protocol

The `--interactive` flag enables a JSON callback protocol over
stdin/stdout for real tool execution. The CLI writes a tool call
request and blocks until the host responds:

**Tool call request** (CLI → stdout):
```json
{"tool_call": {"tool": "query_db", "argument": {"sql": "...", "name": "..."}}}
```

**Tool result response** (host → stdin):
```json
{"tool_result": {"ok": {"rows": [{"id": 1, "name": "Alice"}]}}}
```

This protocol is what the [lambda-tool-python](https://github.com/matchcase/lambda-tool-python)
package speaks; any non-Python host can implement it the same way.

## Testing

```bash
dune runtest
```

The [December verification run](../docs/PLAN_PROGRESS.md#offline-release-verification-2026-12-25)
included 700 λ-RTool tests across 26 suites. Unit tests and QCheck properties
cover selected cases of subtyping, narrowing, evaluation, tool boundaries
and audit behaviour. The [proof obligations](../docs/CLAIM_LEDGER.md)
remain open.

## Language Reference

### Base Types (inherited from λ-Tool)

| Syntax | Description |
|--------|-------------|
| `Unit`, `Bool`, `Int`, `String` | primitives |
| `{f1: T1, f2: T2}` | record (row types) |
| `List T` | homogeneous list |
| `Result<Ok, Err>` | fallible result |
| `!T` | linear (must be used exactly once) |
| `T1 -{Effects}-> T2` | function with effect annotation |

### Refinement Annotations

A refined type is a base type followed by **exactly one** `<...>` refinement.
There is no comma-conjunction and no chaining within a single type: a given
annotation carries one kind only. (Componentwise *subtyping* still combines
the kinds during checking, since meet/join across kinds is decidable, but you
cannot *write* two kinds in one `<...>`.) The element type inside a length-
refined list may itself be refined, since that is a separate nested type.

```
String<{"GET","POST"}>                  -- enum
Int<0..10000>                            -- range
List<len 1..10, Int<0..255>>            -- length list whose element is range-refined
String<len 1..2048>                      -- length
String<pat=Email>                        -- pattern (NAME from the frozen library)
String<:UserId>                          -- brand (the <:Name> form is Brand, not Pattern)
String<sink=SQL>                         -- taint
```

Forms that **do not parse** (each `<...>` is single-kind): comma-conjunction
`String<pat=UUID, :UserId>` and chaining `String<sink=SQL[Final]><len 1..2048>`.

### Effects and Combinators

Tools declare effects from the set `Read`, `Write`, `Network` (combine with
commas: `-{Read, Network}->`). `Pure` denotes the empty effect set and cannot
be mixed with real effects. Iteration combinators are kind-aware:

| Combinator | Callback purity | Effect of result |
|------------|-----------------|------------------|
| `map`      | must be `Pure`  | preserves refinement of element |
| `filter`   | must be `Pure`  | narrows length to upper bound; element refined by predicate |
| `fold`     | must be `Pure`  | accumulator refinement preserved |
| `traverse` | may be effectful (the only effectful iterator) | `Result<List<...>, E>`; refinement of inner element preserved through `Ok` |

### Sanitisers, Coercions, Templates

```
sanitizer name : Input -{Pure}-> Result<Output, ErrEnum>;
coercion  name : Input -{Pure}-> Output;
template_sql template fragments               -- assemble a SQL query from typed fragments
trusted_source name : T from env "VAR";       -- deployer-asserted provenance from an env var
trusted_source name : T from file "path" via sanitizer;  -- or a file, optionally sanitised
```

For a declared `SQL[Final]` parameter, use a host-supplied template with
typed fragments or a host tool declared to return the final query. The
host must review any tool that introduces a certified value.

For the full grammar (audit, brand declarations, narrowing, etc.) see
[paper/SPEC.md](paper/SPEC.md).

## Project Structure

```
lib/
  syntax.{ml,mli}        AST, refinement annotations, narrowing predicates
  typing.{ml,mli}        Bidirectional check/synthesise, componentwise subtyping,
                         narrowing, combinator propagation, refined arithmetic
  refine.{ml,mli}        Per-kind lattice (subtyping / meet / join / ex-falso)
  effects.{ml,mli}       Effect lattice and Pure enforcement
  eval.{ml,mli}          Reference interpreter (fuel-based for termination tests)
  audit.{ml,mli}         `audit` subcommand (sinks, asserters, sanitiser routes)
  openapi.{ml,mli}       OpenAPI / JSON Schema → λ-RTool translator
  context.{ml,mli}       Typing context plumbing
  mock_tools.{ml,mli}    JSON ↔ value bridge (for --mocks and the host protocol)
  parser_helpers.ml      Disambiguation helpers used from the parser
  lambda_rtool.{ml,mli}  Public library API (parse, typecheck, run)
  lexer.mll              Lexer (ocamllex)
  parser.mly             Parser (Menhir)
test/
  test_typing.ml             Type-checker unit tests
  test_claims.ml             Paper claim verification
  test_theorems.ml           QCheck properties for the four soundness theorems
  test_adversarial.ml        Manual exploit programs
  test_refine.ml             Lattice laws (subtyping / meet / join / boundaries)
  test_enum.ml, test_range.ml, test_length.ml, test_pattern.ml,
  test_brand.ml, test_taint.ml                  Per-kind tests
  test_sanitizer.ml          Sanitiser discipline
  test_trusted.ml            Trusted-source startup binding
  test_runtime.ml            Reference interpreter
  test_template.ml           Template combinator and fragment positions
  test_assert_sink.ml        `dangerously_assert_sink` and the audit log
  test_narrowing.ml          Narrowing rules under match / if / let / linear
  test_combinator_refine.ml  map / filter / fold / traverse refinement propagation
  test_bidirectional.ml      ⇐ / ⇒ mode behaviour at every construct
  test_openapi.ml            OpenAPI translator
  test_audit.ml              `audit` subcommand and strict-mode thresholds
bin/
  main.ml                CLI entrypoint
examples/
  taint_sql.ltool         Taint kind: raw input → sanitiser → template_sql → sink
  brand_userid.ltool      Brand + Pattern: nominal IDs minted via UUID coercion
  enum_state.ltool        Enum: closed-state-machine narrowing under `if`
  range_pagination.ltool  Range + Length: bounded page sizes and fan-out
  email_workflow.ltool    Base λ-Tool: traverse + Result handling
  sql_pipeline.ltool      Base λ-Tool: data pipeline with Result match
paper/
  main.pdf               Workshop paper
  SPEC.md                Full design document
skill.md                 Claude skill teaching LLMs to generate λ-RTool
```

## Related Projects

- [lambda-tool](https://github.com/matchcase/lambda-tool): the v0.1
  base language (no refinements). λ-RTool is a strict superset
  modulo new keywords.
- [lambda-tool-python](https://github.com/matchcase/lambda-tool-python):
  Python bindings around the CLI's interactive protocol. Works with
  either λ-Tool or λ-RTool binaries (the protocol is the same).
- [minilambda](https://github.com/matchcase/minilambda): minimal
  Claude agent that drives a λ-Tool / λ-RTool synthesis loop.

## Design Principles

- **Closed grammar.** Six refinement kinds keep the checker independent
  of an external solver.
- **Bidirectional checking.** The checker synthesises or checks types
  according to the construct.
- **Restricted iteration.** Programs use `map`, `filter`, `fold` and
  `traverse`. Termination arguments still depend on list bounds and
  callback behaviour.
- **Componentwise refinements.** Narrowing can retain intersections of
  named patterns. Distinct names alone do not imply disjointness.

## License

LGPL-3.0-or-later. See [LICENSE](LICENSE).
© Sarthak Shah (matchcase), 2026.
