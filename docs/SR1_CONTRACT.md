# SR-1 calculus contract and conformance ledger

Updated 2026-12-25.

Scope: `lambda-rtool/lib` and the surface tests under `lambda-rtool/test`.

SR-1 is the deployed fragment currently represented by the parser, checker,
refinement library, and reference evaluator. It is not MR-draft-2026-09 and
this document makes no preservation, progress, linearity, or sanitizer
soundness claim. The tests here are finite conformance checks and falsifiers;
they do not discharge the proof obligations in `paper/SPEC.md`.

## Trust boundary

The intended deployment boundary treats the host-owned environment as the
only source of trust introductions. It contains registered tools, their
declared input/output refinements, brands, coercions, sanitizers, trusted
sources, and SQL template literals. In SR-1's parser/checker, declarations are
accepted as source input; the current repository does not authenticate the
deployer who wrote them. A generated program may reference these entries and
may use the closed SQL fragment and template forms, but it cannot add a
trusted declaration through an ordinary term. `trusted`, `coercion`, sanitizer
declarations, and trusted-source declarations therefore remain an external
deployment review obligation.

Runtime checks establish representation properties at tool boundaries, notably
named Pattern checks. They do not authenticate a brand, sanitizer, template,
or host declaration. The reference executor is a test host and its placeholder
results are not evidence that an external tool is correctly annotated.

## SR-1 operation and failure table

The table records the actual public call paths. “Fallback” means a defined
conservative result; “reject” means a parser/checker/runtime error. An
operation absent from the AST is unsupported, even when the draft calculus
specifies its desired rule.

| Area / operation | Supported SR-1 path | Defined result or fallback | Rejection / failure | Evidence |
|---|---|---|---|---|
| Enum meet/join | `Refine.enum_meet`, `enum_join` | Set intersection; union when same carrier, otherwise top (`None`) | None for cross-carrier join | `test_refine`, `test_enum` |
| Range meet/join | `range_meet`, `range_join` | Intersection; convex hull | Empty meet is range bottom | `test_range`, `test_sr1_contract` |
| Range `+,-,*` | `range_add`, `range_sub`, `range_mul` | Exact machine-bounded hull | `HullOverflow`; surface operation must be lifted to `Result<…,"Overflow">` | `test_range`, `test_sr1_contract` |
| Range negation | `range_neg` | Exact hull when representable | `HullOverflow` | `test_sr1_contract` |
| Range `/`, `mod` | `range_div`, `range_mod` | Conservative hull; zero divisor totalizes to `0` | No exception in the helper; host policy remains part of the contract | `test_range` |
| Length | refined `String`/`List`, `Length` term | Length is checked/sharpened by typing | malformed negative length rejected | `test_length`, `test_sr1_contract` |
| `take` / `drop` | No corresponding SR-1 AST constructor or evaluator branch | None; MR formula is specification only | Surface use is unsupported/rejected | this ledger; `Syntax.term` |
| Pattern input/output | tool execution boundary | matching values delegate/return `Ok` | mismatch currently escapes as evaluator `PatternViolation` (not the program `Err` arm) | `test_pattern`, `test_sr1_contract` |
| Sink fragment intro | `SqlFrag` and `sql_*_frag` | opaque position-tagged fragment | wrong source type/position rejected by checker | `test_sql_template`, `test_taint` |
| SQL template | `TemplateSql` | `Ok` final string on arity/position match | `Err` template mismatch; malformed template rejected | `test_sql_template` |
| String edits | no general concat/substring/replace term in SR-1 | no certification-preserving path is exposed | unsupported syntax; certification must not be inferred | `Syntax.term`; taint tests |
| Result construction/consumption | `Ok`, `Err`, exhaustive `Match` | Result values are runtime values | unhandled Result rejected statically; wrong match target is runtime type error | `test_typing`, `test_runtime` |
| Linear application | `TLinear`, `Use`, evaluator used flags | one dynamic wrapper consumption | second use reports `LinearAlreadyUsed`; closure duplication proof is open | `test_typing`, `test_runtime` |
| Bounded combinators | `Map`, `Filter`, `Fold`, `Traverse` | list result / Result list according to checker | malformed callback/list is runtime type error; callback effect limits are not proved | `test_combinator_refine`, `test_runtime` |
| Tools | declared `Tool` / `Exec` | host executor result wrapped in `Ok`/`Err` | unknown tool, host failure, malformed result, boundary violation | `test_runtime`, `test_pattern` |

The table deliberately distinguishes checker rejection from evaluator failure.
An accepted path must have a defined evaluator branch or be rejected before
execution. Aggregate test counts do not establish that condition.

## Staged conformance obligations

Stage 1 (trust and domains) is partially implemented: SR-1 has componentwise
Enum, Range, Length, Pattern, Brand, and Taint representations, and the checker
rejects several malformed introductions. Pattern intersections can retain multiple names in
`PatAnd`. The [overlap test](../lambda-rtool/test/test_sr1_contract.ml)
checks that the intersection of `IntegerString` and `DecimalString`
accepts the shared witness `"12"`. Brands remain nominal. The finite tests check monotonicity and conservative
range arithmetic over small values, but do not prove the refinement invariant.

Stage 2 (elaboration and execution) has executable evidence for Pattern
boundary failures, overflow lifting, SQL template mismatch, and Result
consumption. The evaluator's host exceptions and default tool behavior remain
assumptions of this reference implementation. `take`/`drop`, arbitrary string
editing, and a complete malformed-output matrix are outside SR-1.

Stage 3 (resources and metatheory) is open. Dynamic linear flags catch repeated
use of one wrapped value in the evaluator, while the higher-order closure
argument and callback effect budgets require a separate core semantics and
proof. T10/T11 therefore remain conditional targets.

## Falsifiers retained by this artifact

The seven `test_sr1_contract` cases cover finite arithmetic containment,
explicit overflow, runtime multiplication overflow, overlapping Pattern
names, partial Brand/sink joins, unsupported `take`, and malformed Pattern
input. A Pattern violation still exits the evaluator outside the program's
`Err` arm. The separate [boundary tests](../lambda-rtool/test/test_boundary.ml)
check selected Range, Length and Enum outputs with a simulated executor.

Passing these tests means only that the checked finite examples agree with the
declared SR-1 behavior. It does not certify the host trust assumptions,
generated-program provenance, arbitrary-value preservation, termination,
exactly-once effects, or any theorem named T5–T11.
