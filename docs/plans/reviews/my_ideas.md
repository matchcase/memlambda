# Fable's own ideation pass (to merge into IMPROVEMENTS during integration)

1. **Justified cache invalidation** (merge into T1.1). Cache synthesized
   programs keyed on the *justification frontier*: the memories m1..mk that
   were in the synthesis prompt. Reuse is valid iff all mi still hold (ATMS
   gives exact dependency tracking); retraction of any mi invalidates the
   cached program automatically. Cache invalidation via truth maintenance;
   the TMS solves the classic hard problem for free.

2. **Nogood-driven pitfall memory** (new, strong). When synthesis fails a
   typecheck, commit (task-pattern, error-class, fix-that-worked) as a
   memory. Synthesizer prompt gains a "known pitfalls" section recalled by
   task similarity. Measurable: repair rounds should DECREASE over agent
   lifetime; the agent learns to write well-typed code across episodes
   WITHOUT fine-tuning. Perfect long-running metric; pairs with T1.2.

3. **Time-travel audit / deterministic replay** (new, strong). The log +
   episodes + committed program texts + LLM outcomes = the agent's entire
   life is replayable. `memd replay <episode>` reconstructs what was
   believed AT THE TIME and why the action was taken. "Why did you do that
   last Tuesday" is answerable exactly. Compliance/audit story; near-free
   given existing durability (needs: as-of queries over the event calculus;
   holds_at(t) already exists conceptually).

4. **Source-ranked revision** (new, cheap, important). Tag assumptions with
   source class (user-taught > tool-observed > llm-inferred). Contradiction
   resolution defaults to trust order instead of recency; ties → T2.4
   clarification. Makes revise() defensible instead of mechanical.

5. **Answer-only-from-justified-beliefs** (new, demo-worthy). `memd ask`
   must ground every answer in recalled memories; renders citations from why
   chains; refuses ("I don't know, here's what I'd need to believe") when
   recall is empty. Anti-hallucination for the QA surface, enforceable
   because answers become justified memories themselves.

6. **Counted tokens / effect budgets** (small). Generalize linear !T to
   counted tokens: a standing task's prelude grants at most N Write calls
   per episode. Cheap typechecker extension + runtime enforcement; good for
   left-running safety story.

7. **Morning briefing / beliefs diff** (demo). `memd log --since` +
   `memd beliefs --diff`: episodes run, beliefs revised (with reasons),
   clarifications pending. One LLM render call over exact log content.

8. **LLM-free soak harness** (eval infra). Random well-typed program
   generator (QCheck term generator exists in spirit) driving the
   executor+memory loop for 10^5 episodes: long-running credibility (leak
   hunting, compaction validation) with zero LLM cost.

9. **Counterfactual pre-flight gating** (research tier). Before executing a
   Write-effect program, spawn a hypothetical world assuming the negation of
   each low-trust supporting belief; if the plan's justification collapses
   under any single flip, downgrade to ask-first. Uses existing hypothetical
   focus contexts. "Is this action robust to my being wrong?"
