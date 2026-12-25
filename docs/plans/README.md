# memlambda planning documents (2026-07-07)

Produced in one build→critique→rebuild loop: seed drafts, two rounds of
adversarial subagent review (deepseek-v4-pro, qwen3.7-max, kimi-k2.7-code
via opencode), one blue-sky ideation pass, plus code-verified anchors.
Raw review outputs: `reviews/` (provenance for every v2/v3 change).

- **IMPROVEMENTS.md**: the roadmap. T0 eval infrastructure → T1
  paper-critical capabilities → T2 long-running strength → T3 research
  directions (incl. triaged ideation appendix). Start here.
- **PAPER.md**: main-conference paper plan. Thesis, threat model, four
  scoped claims with experiments/metrics, theorem statements, section
  budget, dependency-ordered work items (W1..W12).
- **AGENT.md**: "memd", the demonstration agent (standalone CLI +
  pi-harness packagings), scripted demo beats mapped to paper claims,
  falsifiable dogfood milestone.

Reading order for a new contributor: PAPER §1–3 (what we claim) →
IMPROVEMENTS T0+T1 (what to build first) → AGENT §2–3 (what it becomes).
The two capability keystones are IMPROVEMENTS T2.1 (intent-log crash
resume) and T1.1 (procedural memory); the proof keystone is T0.2.
