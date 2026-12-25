# **LLM Research: Consolidated Research Context**

**Independent researcher:** Sarthak Shah (matchcase)\
**Coverage:** 2025–December 1, 2026, including research ideas, experiments, implementations, architectural proposals, and speculative discussions across multiple conversations.\
**Purpose:** A self-contained research context that can be supplied to another LLM, allowing it to continue technical discussions without requiring the researcher to re-explain previous work.

I have reconstructed this from our previous conversations, available research summaries, experimental records, and relevant correspondence. I distinguish between your original proposals, jointly developed formulations, assistant-suggested extensions, and experimentally supported results. Some older conversations could only be partially recovered, so this is a comprehensive reconstruction rather than a verbatim archive.

# **1. Researcher profile and overarching research philosophy**

The researcher has a master's degree in mathematics and experience in AI security, open-source development, and systems engineering.

Primary research interests include:

- Alternative architectures for LLM reasoning.
- Formal logic, type theory, and constrained decoding.
- Parallel and non-autoregressive reasoning.
- Mechanistic interpretability and AI safety.
- Semantic representations and latent-space computation.
- Agent orchestration and formally verified AI systems.
- Computational efficiency and alternative learning mechanisms.
- Memory, attention, and epistemic state management.
- Foundational questions concerning computation, intelligence, and selection.

The researcher is particularly interested in **changing the computational structure within which intelligence operates**, rather than simply scaling existing architectures, improving prompts, or adding conventional agent frameworks.

A recurring intuition is that many limitations of contemporary LLMs arise because they are required to represent reasoning through an unnecessarily general, sequential, natural-language interface.

Instead of expecting the model to learn every desirable property statistically, investigate whether those properties can be induced through:

- Formal restrictions on representable outputs.
- Architectural constraints on the search space.
- Learned constraints on latent representations.
- Explicit structures for maintaining knowledge and uncertainty.
- Alternative mechanisms for allocating computation.

The researcher prefers mathematically precise, literature-grounded discussions and is comfortable pursuing speculative hypotheses, provided that speculation is clearly distinguished from established results.

Importantly, the research ideas below should **not automatically be amalgamated into a single architecture**. The researcher has previously rejected combining superficially related ideas before independently sharpening and validating their underlying hypotheses.

# **2. Research portfolio overview**

| Research direction                                      | Approximate period | Maturity                      |
| ------------------------------------------------------- | ------------------ | ----------------------------- |
| λ-Tool: typed tool composition                          | 2025–26            | Implemented and evaluated     |
| Λ-Agent: typed agent orchestration                      | Jan 2026 onward    | Formal design / prototype     |
| Formal logical decoding and typed-token gating          | Sep 2026           | Architectural proposal        |
| ATMS-based reasoning architecture                       | Sep 2026           | Architectural proposal        |
| Parallel reasoning through learned semantic constraints | Nov 2026           | Research hypothesis           |
| Continuous Thought Machine with multiple clocks         | Jul 2025           | Architectural exploration     |
| nanoGPT and enwik8                                      | Jul 2025 onward    | Experimental direction        |
| Corpus-conditioned token prediction                     | Oct 2026           | Research hypothesis           |
| Kanji concept vectors                                   | Oct 2026           | Experimental proposal         |
| Semantic depth and width compression                    | Oct 2026           | Architectural proposal        |
| Speculative halting of conceptualization                | Oct 2026           | Research hypothesis           |
| Separate reasoner and explanation models                | Oct 2026           | Architectural proposal        |
| Conceptual memory compression and recency               | Oct 2026           | Research hypothesis           |
| Meta-selection and observational equivalence            | Oct 2026           | Toy experiments conducted     |
| Neuron activation and post-training defattening         | Oct–Nov 2026       | Speculative                   |
| Learning through complementary computation              | Oct–Nov 2026       | Speculative                   |
| Latent trajectories for misalignment detection          | Oct 2026           | Experimental proposal         |
| Deep learning for photonic branching                    | Oct 2026           | Early hypothesis              |
| Intelligence and AI-induced psychological feedback      | Oct 2026           | Essay / conceptual hypothesis |

# **3. Formal methods, typed orchestration, and reasoning**

## **3.1 λ-Tool: Prescriptive typed IR for LLM tool composition**

**Status: The most concretely implemented and evaluated project in the recovered research history.**

Associated website: [blog.coldboot.org](https://blog.coldboot.org?utm_source=chatgpt.com)

### **Core motivation**

Conventional LLM tool calling relies heavily on the model correctly generating tool arguments, sequencing operations, handling failures, and respecting operational constraints.

Rather than treating these as purely statistical problems, design a restricted intermediate representation in which certain classes of incorrect behavior are structurally unrepresentable.

An LLM generates a program in a constrained, explicitly typed DSL. The program is verified before execution.

The goal is not just descriptive validation of what the LLM generated, but **prescriptive restriction of what an acceptable generated program can express**.

### **Recovered implementation properties**

- Heavily restricted OCaml-based DSL.
- Explicit, strict typing.
- Exhaustive handling of `Result` values.
- Row-typed field access.
- Linear `WriteToken` semantics to prevent prohibited reuse during retries.
- Bounded termination of the orchestration language.
- Verification before execution.

For example, instead of relying on instructions telling an LLM to handle every possible tool failure, use a type system in which failure handling is mandatory.

A type-checking failure can be returned to the generating LLM as structured feedback, allowing it to regenerate or repair the program.

### **Reported evaluation**

Implementation size

# **\~2,350 LOC**

OCaml implementation

Property-based tests

# **120,000**

Across 12 tested properties

Counterexamples found

# **0**

Within the reported test suite

Generation validity

# **\~96%**

92 of 96 generated programs

According to the recovered February 11, 2026 submission correspondence, all successfully type-checked programs executed correctly in the reported evaluation.

These are historical, researcher-reported results, not independently replicated measurements. Absence of property-test counterexamples is also not equivalent to a mathematical proof.

### **Related work and positioning**

Previously discussed systems include:

- Anthropic Programmatic Tool Calling.
- Agentica.
- BoundaryML/BAML.
- ReAct.
- Structured generation and schema-constrained outputs.

The researcher has expressed the view that λ-Tool provides stronger correctness guarantees and potentially better operational accuracy than several competing approaches.

However, comparative superiority has **not been established at scale**, partly due to limited compute resources.

### **Broader significance**

λ-Tool provides the intellectual foundation for subsequent research into formally constrained reasoning:

> Rather than teaching an LLM not to make a certain mistake, construct a representational system in which that mistake cannot be expressed as a valid operation.

This principle later extends from tool composition to agent composition, logical inference, and parallel reasoning.

## **3.2 Λ-Agent: Typed Lambda Calculus for Agent Orchestration**

**Status: Formal research proposal with specification and prototype development discussed.**

The distinction between λ-Tool and Λ-Agent is important.

λ-Tool concerns the composition of tool calls. Λ-Agent concerns the composition of **agents themselves**.

### **Original proposal**

Have an orchestrator LLM generate a term in a restricted typed lambda calculus, where sub-agents are represented as typed primitives or constants.

Agent coordination becomes evaluation of a typed term rather than a loosely structured conversation between agents.

Conceptual architecture of Λ-Agent.

### **Formal structure**

A representative minimal formulation uses types such as:

\\[ \tau ::= B \mid \tau_1\to\tau_2 \\]

And terms such as:

\\[ t ::= x \mid c \mid \lambda x:\tau.t \mid t_1\\,t_2 \\]

Where:

- \\(B\\) represents base types.
- \\(c\\) represents a primitive or agent constant.
- Agent types specify input and output contracts.
- Lambda application represents composition and coordination.

These equations are a minimal illustrative formulation, not necessarily the complete latest specification.

An example agent signature might be:

\\[ \mathrm{Research}: \mathrm{Question}\to\mathrm{Evidence} \\]

A higher-order agent could accept another agent as an argument, allowing reusable orchestration combinators and higher-order composition.

### **Design constraints**

The researcher explicitly prefers a restricted, non-Turing-complete object language over arbitrary program synthesis.

Desired properties include explicit typing, no unnecessary Hindley–Milner inference, predictable evaluation semantics, higher-order composition, statically analyzable dependencies, and the possibility of parallel execution.

OCaml and Racket were discussed as potential implementation hosts. A TypeScript reducer/prototype was also part of later development discussions.

### **Failure as a recoverable stuck term**

One of the most interesting aspects of the proposal is treating execution failure not merely as an exception, but as a recoverable computational state.

Suppose evaluation reaches:

\\[ t=E[a(v)] \\]

Where \\(E\\) is an evaluation context and agent \\(a\\) fails while processing value \\(v\\).

Instead of discarding the entire orchestration:

1. Preserve the evaluation context.
2. Preserve successfully computed intermediate values.
3. Identify the failed subterm and its required type.
4. Ask an Architect model to synthesize a replacement.
5. Verify that the replacement has the appropriate type.
6. Resume evaluation.

Conceptually, the recovery operation is:

\\[ E[t\_{\mathrm{failed}}] \longrightarrow E[t\_{\mathrm{replacement}}] \\]

Subject to an appropriate typing and effect contract for the replacement.

This makes failure recovery a form of **type-preserving program repair**.

The calculus intentionally permits certain effect-related stuck states even when a term is well typed. Accordingly, conventional progress theorems would need to be reformulated to distinguish successful reduction, values, and explicitly recoverable failures.

Type preservation alone does not guarantee semantic equivalence or safe recovery from irreversible external side effects.

### **Evaluation methodology**

An important previously discussed experimental choice is using an **oracle Architect**.

An oracle recovery agent can isolate the properties of the orchestration calculus from the imperfect reasoning abilities of the LLM responsible for generating repairs.

Potential metrics include:

- State preservation after failures.
- Time and computation required for recovery.
- Number of unnecessarily repeated operations.
- Successful recovery rate.
- Type validity.
- Parallel execution opportunities.
- Comparative orchestration reliability.

### **Post-ReAct framing**

A previously developed conceptual progression is:

**Loop**

ReAct

**Script**

Programmatic calling

**Term**

Typed orchestration

This is a proposed research narrative, not a claim that all agent systems fit neatly into these three categories.

Publication discussions included ICLR agent-related workshops and, for more formal developments, PLDI and ICFP.

## **3.3 Typed-token-gated logical decoding**

**Status: Architectural proposal, extending the philosophy of λ-Tool into reasoning itself.**

The researcher proposed restricting the actual token-generation process using a formal representation of reasoning.

Rather than generating unrestricted natural-language reasoning and subsequently checking it for logical validity, construct a decoding mechanism where inadmissible logical operations cannot be emitted as valid reasoning steps.

A representative formulation is:

\\[ \mathcal A(s)= \\{a:\operatorname{Valid}(s,a)\\} \\]

Where \\(s\\) is a structured reasoning state and \\(\mathcal A(s)\\) is the set of admissible next actions.

The model's distribution is restricted to that set:

\\[ p'(a\mid s)= \frac{p(a\mid s)\mathbf 1[a\in\mathcal A(s)]} {\sum\_{b\in\mathcal A(s)}p(b\mid s)} \\]

The central research question is what kind of formal representation is expressive enough to support useful reasoning while remaining restrictive enough to exclude targeted classes of errors.

Important distinctions:

- Grammar-constrained decoding ensures syntactic validity.
- Type-constrained decoding can ensure structural or semantic contracts.
- Logical admissibility can restrict inference steps.
- None of these alone guarantees the truth of premises or the correctness of empirical conclusions.

The goal is not necessarily to make all hallucinations impossible. It is to make **specific, formally identifiable error classes unrepresentable**.

This research direction was also designed with parallel reasoning in mind.

## **3.4 ATMS and heterogeneous formal reasoning systems**

**Status: Substantial architectural exploration.**

ATMS stands for **Assumption-based Truth Maintenance System**.

The researcher is interested in building an advanced reasoning system inspired by approximately 10–20 existing expert-system formalisms rather than relying exclusively on the conventional LLM reasoning loop.

An ATMS maintains beliefs, assumptions, justifications, dependency structures, alternative contexts, and inconsistent assumption combinations.

For example, the conclusions

\\[ A\land B\Rightarrow C \\]

and

\\[ D\Rightarrow\neg C \\]

can coexist as conditional conclusions supported by distinct assumption environments.

The system does not need to collapse prematurely into a single narrative.

### **Proposed architectural direction**

Use a relatively weak, shared reasoning IR to support heterogeneous formal reasoning mechanisms, rather than forcing every expert-system formalism into one excessively expressive calculus.

The jointly developed formulation divides cognitive work into three categories:

| Operation | Responsibility                                        |
| --------- | ----------------------------------------------------- |
| Deduce    | Apply formally admissible inference rules             |
| Choose    | Rank and select promising admissible actions          |
| Invent    | Generate new hypotheses, concepts, or representations |

Previously developed division of reasoning responsibilities, with explicit maintenance of alternative epistemic states.

The formal kernel determines admissibility and maintains dependencies. Learned System One-style models or smaller candidate-ranking models determine which actions are promising. Generative LMs invent possibilities that the formal system cannot enumerate independently.

### **Candidate explosion**

A central problem is combinatorial explosion in the number of possible reasoning actions and assumption environments.

Previously discussed mitigation strategies include:

- Lazy materialization of candidates.
- Nogood pruning.
- Learned candidate ranking.
- Dependency-aware scheduling.
- Maintaining partially specified reasoning states.
- Avoiding unnecessary enumeration of all combinations.

### **Condensed research hypothesis**

**Reasoning is search over structured, partially specified epistemic states.**

Formal machinery defines which operations are admissible and maintains consistency relationships. Learned models provide heuristic guidance and invention. Explicit scheduling allows independent reasoning operations to occur concurrently.

A research notebook was previously organized around architecture, reasoning IR, formal decoding, ATMS lineage, parallel/non-autoregressive reasoning, System One, candidate explosion, training, evaluation, literature, and open questions.

This remains a research architecture, not an experimentally established replacement for autoregressive LLM reasoning.

# **4. Parallel thinking and non-autoregressive reasoning**

## **4.1 Learned semantic constraints on parallel reasoning branches**

**Date:** November 18, 2026\
**Status:** Original research hypothesis; no recovered experimental results.

This is one of the researcher's more recent architectural proposals.

The underlying problem is that naively running multiple reasoning branches often results in substantial duplication. Different branches may use different words while exploring essentially the same conceptual solution space.

Consequently, increasing the number of parallel reasoning branches does not necessarily produce a proportional increase in useful reasoning coverage.

### **Original proposal**

> We can limit what embedding sequences can be emitted by each branch based on vector embeddings.

The researcher hypothesizes that if conceptual overlap between reasoning branches can be restricted with sufficient accuracy, an LLM could execute up to \\(N\\) parallel reasoning branches, obtaining faster and potentially better solutions until diminishing returns dominate.

Crucially, the researcher clarified:

> We will be using a neural network/DL model to constrict the reasoning space.

This is not simply an approach based on prompting different agents to adopt different perspectives. Nor is it merely clustering completed chains of thought.

The proposed mechanism actively influences which conceptual trajectories each branch is allowed to explore.

Branch A

Branch B

Branch C

### **Possible mathematical formulation**

The following is an illustrative formalization of the proposal, not an established architecture.

Let branch \\(i\\) produce a sequence of hidden representations:

\\[ H_i=(h\_{i,1},h\_{i,2},\ldots,h\_{i,T_i}) \\]

Let a learned function produce a representation of the conceptual trajectory:

\\[ z_i=f\_\theta(H_i) \\]

A branch-specific controller modifies the generation distribution to reduce unwanted overlap between \\(z_i\\) and the conceptual trajectories of other branches.

One possible objective is:

\\[ \mathcal L= \mathcal L\_{\mathrm{task}} +\lambda\mathcal L\_{\mathrm{overlap}} \\]

However, simply penalizing cosine similarity between hidden-state vectors would probably be insufficient. Representational dissimilarity need not correspond to meaningfully distinct reasoning strategies.

The interesting research contribution would therefore concern **learning what constitutes redundant reasoning and actively controlling its occurrence during inference**.

### **Evaluation questions**

- Does conceptual diversity improve solution accuracy at equal FLOPs?
- Can branches share necessary foundational reasoning without redundantly exploring the same solution?
- How much synchronization is required between branches?
- Can the controlling network operate cheaply enough to preserve latency improvements?
- Can the controller distinguish superficial linguistic variation from genuinely different approaches?
- What happens when the correct solution requires several branches to converge on the same intermediate insight?
- How does marginal reasoning utility scale with \\(N\\)?

Relevant comparison points for future research include self-consistency, best-of-\\(N\\), Tree of Thoughts, diverse decoding, multi-agent reasoning, learned search heuristics, and parallel test-time computation.

The key distinguishing intention is **online, learned restriction of the conceptual search space**, not merely sampling multiple outputs.

## **4.2 Relationship to the formal reasoning architecture**

The September 2026 formal reasoning architecture and the November 2026 semantic branch restriction proposal are related but should remain separate research projects.

| Formal parallel reasoning            | Learned semantic parallel reasoning    |
| ------------------------------------ | -------------------------------------- |
| Explicit symbolic states             | Latent conceptual states               |
| Formal admissibility                 | Learned admissibility or diversity     |
| Dependency-based scheduling          | Conceptual specialization              |
| Stronger potential guarantees        | Greater representational flexibility   |
| Explicit proof and belief structures | Implicit neural reasoning trajectories |

A future integration is conceivable, but it is not necessary for either hypothesis to be independently valuable.

# **5. Alternative neural architectures and temporal computation**

## **5.1 Continuous Thought Machine with heterogeneous clocks**

**Date:** July 21, 2025\
**Status:** Architecture exploration; CTM fork reported, experimental outcomes not recovered.

The researcher explored Sakana AI's Continuous Thought Machine (CTM) architecture and modifications involving multiple internal clocks or tickers.

The central intuition is that internal computation need not occur at a single uniform temporal frequency.

Different computational units could specialize in different temporal scales:

- Fast units update frequently and respond to immediate information.
- Medium-speed units maintain intermediate patterns.
- Slow units preserve longer-lived internal state.

Illustrative three-band CTM with update periods of 1, 4, and 16 ticks.

A previously suggested low-compute implementation used three shared clock bands:

\\[ \tau\in\\{1,4,16\\} \\]

With gated recurrent updates:

\\[ h\_{t+1}=(1-G_t)\odot h_t+ G_t\odot\operatorname{MLP}(h_t) \\]

Potential extensions discussed included learned clock assignments, group-level softmax weights, stochastic tick jitter, hierarchical clocks, phase offsets, and synchrony regularization.

These implementation details were assistant-suggested directions, not all independently originated or implemented by the researcher.

Open questions include whether heterogeneous clocks improve temporal representation, how skipped updates interact with synchrony measurements, and whether the architecture actually reduces computation at equal accuracy.

Clockwork RNN was discussed as a relevant architectural precedent.

## **5.2 nanoGPT, enwik8, and low-compute architecture experimentation**

**Date:** July 2025 onward.

The researcher has explored modifications to nanoGPT and is interested in evaluating unconventional neural architectures using relatively small, computationally affordable experiments.

The enwik8 benchmark is particularly relevant.

enwik8 is a byte-level language modeling/compression benchmark derived from Wikipedia data. It permits quantitative comparison using bits per byte rather than relying exclusively on subjective assessments of generation quality.

The researcher previously asked about comparisons against:

- mLSTM.
- FS-LSTM-4.
- cmix v13.
- T12.
- Modified nanoGPT architectures.

The researcher later explicitly corrected references to “enwiki” to **enwik8**.

Potential nanoGPT modifications discussed included normalization changes, attention efficiency, deeper architectures, gated residual connections, alternative positional representations, and small-scale experimental training.

The researcher's broader interest is in testing architectural hypotheses without requiring frontier-model training budgets.

No reliable benchmark improvements attributable to the researcher's own nanoGPT modifications were recovered.

# **6. Conceptual representations and latent-space computation**

## **6.1 Kanji as a natural laboratory for concept vectors**

**Date:** October 17, 2026\
**Status:** Original experimental proposal.

The researcher is interested in how Japanese kanji encode conceptual relationships across multiple words.

For example, a single kanji may contribute a related semantic component to numerous lexical items without uniquely determining the complete meanings of those items.

The proposal is to train representations of a kanji using the conceptual information contained in words that include it, then observe how the associated character is produced in conversation.

The researcher connected this directly to Anthropic's work involving emotion vectors in language models.

The proposed analogous intervention would target concepts associated with kanji rather than emotions.

Illustrative example of conceptual information distributed across compounds containing 電 (den).

### **Broader questions**

The researcher is interested in whether Japanese and English language modeling involve meaningfully different relationships between lexical prediction and conceptual prediction.

Possible questions include whether kanji provide unusually useful supervision for compositional semantic representations, whether common conceptual directions can be recovered across different compounds, and whether those directions causally influence character generation.

A very small LLM may be sufficient for initial experiments.

A potential experimental workflow would be to derive conceptual directions from training compounds, test them on held-out compounds, intervene in intermediate activations, and measure effects on contextually appropriate kanji generation.

This workflow is a proposed operationalization, not a recovered completed experiment.

Important confounders include tokenization, orthographic frequency, phonetic components, polysemy, historical changes in character meanings, and non-compositional compounds.

The hypothesis should not assume that Japanese necessarily induces superior conceptual reasoning merely because its writing system provides different semantic cues.

## **6.2 Semantic depth compression**

**Date:** October 28, 2026\
**Status:** Architectural hypothesis.

The researcher proposed investigating whether neural computation can stop processing a representation once its relevant meaning has sufficiently stabilized.

In conventional transformers, hidden representations pass through a predetermined sequence of layers.

However, different inputs or conceptual units may require different amounts of computation.

The research question is whether conceptual stability can be detected before all available layers have executed.

Let:

\\[ h\_{\ell+1}=F\_\ell(h\_\ell) \\]

If the task-relevant conceptual information in \\(h\_\ell\\) is already sufficiently close to that obtainable from deeper computation, then some later computation may be avoidable.

The important quantity is not necessarily raw hidden-state similarity between consecutive layers. It is whether the **meaningful computational work** of the later layers remains necessary.

This intersects with early-exit models, adaptive computation, layer skipping, and latent prediction. The researcher is particularly interested in a conceptual interpretation of these mechanisms.

## **6.3 Semantic width compression**

A second, related proposal concerns reducing the number of representational units rather than the number of sequential layers.

Multiple tokens may collectively represent a single conceptual unit. Maintaining separate full representations of those tokens throughout every stage of computation could be inefficient.

The hypothesis is that multiple token representations can be consolidated into fewer latent conceptual representations when doing so preserves relevant information.

Illustrative semantic-width reduction across computational layers.

The researcher clarified that concept vectors should be actual latent-space structures, rather than simply discrete semantic labels assigned externally.

Potential challenges include reconstructing token-level information, preserving compositional binding, deciding when to merge concepts, and preventing irreversible loss of distinctions that become important later.

## **6.4 Speculatively halting conceptualization**

The semantic-depth idea developed into a more specific proposal:

> Speculatively halt conceptualization.

Instead of evaluating every stage of conceptual computation, predict what the resulting deeper representation would be.

One proposed mechanism is to group layers into meta-layers and train each meta-layer to approximate the representation produced by a subsequent meta-layer.

For example:

\\[ \widehat h\_{\ell+k}=P\_\ell(h\_\ell) \\]

With a predictive objective such as:

\\[ \mathcal L\_{\mathrm{pred}}= d\left( P\_\ell(h\_\ell), \operatorname{sg}(h\_{\ell+k}) \right) \\]

Here, \\(P\_\ell\\) predicts a future representation, \\(d\\) is a representation distance, and \\(\operatorname{sg}\\) denotes an optional stop-gradient operation.

The equation is an illustrative formalization of the recovered meta-layer prediction idea.

The research intuition is analogous to speculative execution, but applied to intermediate conceptual computation rather than merely predicting future output tokens.

If the model can cheaply anticipate the outcome of more expensive internal computation, it may be able to skip portions of that computation.

The difficult question is how to determine that a speculative representation is sufficiently accurate **without paying the full computational cost of producing the representation it replaces**.

enwik8 was identified as a potential benchmark for initial tests.

No validated computational savings or accuracy results were recovered.

# **7. Reasoning efficiency and learning mechanisms**

## **7.1 Separate reasoning and explanation models**

**Date:** October 24, 2026\
**Status:** Original architectural proposal.

The researcher proposed separating the act of solving a problem from the act of explaining how the solution was obtained.

Contemporary reasoning models are often expected to generate reasoning traces that perform several jobs simultaneously: advance computation, express intermediate results, remain linguistically intelligible, and explain the reasoning to a human.

These objectives may be unnecessarily entangled.

### **Proposed architecture**

The reasoner would be trained using reinforcement learning to solve problems without needing to produce human-oriented explanations.

The researcher suggested giving a slight advantage to shorter reasoning blocks, thereby encouraging economical computation without necessarily forcing excessively aggressive compression.

An illustrative reward is:

\\[ R= R\_{\mathrm{correctness}} -\lambda C(\mathrm{trace}) \\]

Where \\(C\\) measures the computational or representational cost of the reasoning trace.

A second model would transform the compact reasoning trace into an intelligible explanation when required.

### **Central hypothesis**

Human-readable explanation and effective internal computation are distinct objectives and may benefit from distinct optimization processes.

The reasoner could potentially develop compressed representations that are computationally useful even when they are not convenient for humans to read.

Important research risks include unfaithful explanations, information loss in compact traces, reward-induced premature reasoning termination, and increased total system cost when an explanation is always required.

The explanation model should ideally explain the reasoner's actual computational process rather than construct a plausible post-hoc justification for its answer.

No experimental validation was recovered.

## **7.2 Learning through computing what a layer is not**

**Date:** Approximately October–November 2026\
**Status:** Highly speculative; original conversation only partially recovered.

The researcher considered whether learning could be accelerated by computing something complementary to the function performed by a neural layer, rather than relying entirely on conventional backpropagation.

The surviving formulation is:

> Compute what a layer isn't.

The broader motivation appears to concern faster learning and alternatives to standard gradient-based credit assignment.

Possible interpretations include learning complementary functions, computing information excluded by a layer, or explicitly characterizing the residual relationship between desired and actual computation.

However, none of these interpretations should be treated as the researcher's finalized mathematical proposal. The exact definition of the complementary computation was not recovered.

A future LLM continuing this thread should first recover or clarify what “isn't” means mathematically before associating it with existing learning algorithms.

Relevant literature directions could include local learning rules, predictive coding, target propagation, direct feedback alignment, and alternative credit assignment.

There is no evidence that this idea has yet produced a learning algorithm that avoids backpropagation.

## **7.3 Post-training defattening through activation differences**

**Date:** Approximately October–November 2026\
**Status:** Speculative.

The researcher discussed investigating which neurons or activation patterns become prominent when a small LLM produces correct versus incorrect outputs.

The idea was connected to a possible post-training **defattening** process.

The recoverable intuition is that differences between successful and unsuccessful computation might reveal representational or computational structures that can subsequently be compressed, removed, modified, or reorganized.

An illustrative starting point would compare:

\\[ \Delta\_\ell= \mathbb E[h\_\ell\mid\mathrm{correct}] - \mathbb E[h\_\ell\mid\mathrm{incorrect}] \\]

But such observational differences do not establish causality.

A neuron that activates more strongly during correct reasoning might reflect the correct output, problem difficulty, particular tokens, or correlated features rather than actually contributing to correctness.

A rigorous experiment would require intervention, controlled comparisons, matched tasks, and assessment of out-of-distribution consequences.

The exact intended defattening algorithm was not recovered. It should not automatically be equated with ordinary magnitude pruning or with the separate meta-selection experiments described below.

# **8. Memory, attention, and corpus-conditioned inference**

## **8.1 Attention-based memory with conceptual compression**

**Date:** October 13, 2026\
**Status:** Architectural hypothesis.

The researcher wants a memory mechanism based on attention and conceptual similarity rather than merely appending retrieved text to a context window.

Inspired by interpretable emotion and concept vectors, the researcher proposed investigating whether semantically similar memories can be consolidated in latent space.

A crucial requirement is that **recency should influence attention orthogonally to conceptual similarity**.

A conceptual memory should not become semantically different merely because it was encountered more recently.

A possible formulation is to maintain separate variables:

\\[ m_i=(z_i,t_i) \\]

Where \\(z_i\\) is the conceptual representation of the memory and \\(t_i\\) its temporal metadata.

Retrieval could then depend on separately controllable semantic and temporal terms:

\\[ s(q,m_i)= f(q,z_i)+\beta g(t\_{\mathrm{now}}-t_i) \\]

This additive scoring function is an illustrative example, not the final architecture. Orthogonality here could instead be implemented through independent attention channels or other mechanisms.

Relevant questions include:

- How can semantically redundant memories be compressed without erasing contradictory or exceptional information?
- Can episodic information remain recoverable after semantic consolidation?
- Can the system distinguish a frequently repeated belief from a strongly supported belief?
- Can recency be adjusted independently according to the task?
- What determines whether two memories belong to the same concept?

The researcher explicitly objected to prematurely combining this mechanism with other unrelated speculative mechanisms.

## **8.2 Corpus-conditioned token prediction without fine-tuning**

**Date:** October 5, 2026\
**Status:** Original proposal with a relatively straightforward implementation path.

The researcher proposed using a corpus to directly bias token prediction rather than fine-tuning the language model on that corpus.

The intended use case included a corporate corpus whose contents change over time.

The model remains frozen, while statistical information extracted from the corpus influences the probability of token continuations.

For example, the corpus may supply bigram or conditional next-token statistics.

An illustrative logit adjustment is:

\\[ \ell'(v\mid x)= \ell\_{\mathrm{LM}}(v\mid x)+ \alpha\log\left(p_C(v\mid c)+\epsilon\right) \\]

Where \\(p_C\\) is an estimated corpus-based continuation distribution.

A simpler implementation could boost or filter likely continuations according to corpus-derived frequencies.

### **Essential constraint**

Updating or expanding the corpus should not require retraining the underlying LLM.

This creates an alternative to weight-based domain adaptation.

Potential advantages include inexpensive updates, controllable adaptation strength, inspectable corpus influence, and separation between general linguistic competence and changing domain-specific statistics.

Limitations include weak long-range semantic understanding from local statistics, corpus poisoning, overrepresentation of frequent expressions, and failure to distinguish authoritative facts from merely common phrasing.

Relevant comparison directions include cache language models, kNN-LMs, retrieval-augmented generation, dynamic logit biasing, and nonparametric language-model adaptation.

The researcher's primary interest here was simple, mutable statistical conditioning rather than building a full fine-tuning pipeline.

# **9. Foundational research: selection, representation, and intelligence**

## **9.1 Meta-selection hypothesis**

**Date:** October 15, 2026\
**Status:** Philosophical hypothesis with associated toy experiments.

This is one of the more abstract mathematical research directions.

The researcher questioned whether computational inquiry should be understood simply as a search over a pre-existing space of possibilities.

An alternative intuition is that intelligence involves selection at a meta-level, potentially several representational levels removed from the apparent object of selection.

The discussion also challenged biological assumptions about scarcity. A resource can be technically finite while behaving as effectively unlimited relative to a particular consumption process or observational scale.

The researcher asked for counterexamples, condensation of the underlying hypothesis, and experimental attempts to challenge it.

### **Central distinction**

Consider a conventional search problem:

\\[ x^\*=\arg\max\_{x\in X}f(x) \\]

The search operates over an already specified space \\(X\\), with an already specified criterion \\(f\\).

A meta-selection perspective instead considers the selection or construction of:

- The representation of \\(X\\).
- The relevant equivalence relation over \\(X\\).
- The admissible transformations.
- The criteria according to which alternatives become distinguishable.
- The computational process through which selection occurs.

The deeper question is whether some properties associated with intelligence arise not from improved selection within a space, but from the ability to transform the space and its effective selection mechanisms.

This is a reconstruction of the conceptual thread, not a finalized mathematical theory.

## **9.2 Representation equivalence experiments**

Two associated experimental records were recovered and are summarized below (historical summary, not runnable source):

- `metaselection_experiment.py`: **not present on disk**; referenced only as a historical summary. See `records/REDTEAM_VERDICT.md`, `records/NEXT_SESSION_HANDOFF.md`, and `records/RESEARCH_PORTFOLIO_MAP.md` for the recovery note (no runnable copy is available in this checkout).
- `metaselection_experiment_2_review.md`: likewise not present as a standalone file; its findings are summarized in this section.

The first experiment considered functionally equivalent neural representations.

For example, multiple networks implement:

\\[ f(x)=\operatorname{ReLU}(x) \\]

But their intermediate representations are:

\\[ h_Q(x)=Q\operatorname{ReLU}(x) \\]

With output decoding:

\\[ f_Q(x)=Q^{-1}h_Q(x) \\]

For any suitable invertible \\(Q\\), these networks implement the same unmodified function.

Nevertheless, the internal representations may differ significantly in activation density, intervention locality, robustness, and sensitivity to neuron ablation.

Representations examined included identity, Hadamard, random orthogonal, and scaled coordinate systems.

Measurements included neuron ablation error, target-feature knockout, representation density, weight norms, and the support required for particular edits.

In a recovered summary, representation density varied between 1 and 32 under the examined constructions.

### **Important result**

Functionally equivalent systems can become distinguishable under different observational or intervention regimes.

However, this does not automatically establish that one representation is universally superior.

A subsequent experiment used reversible finite-field linear encodings to investigate the underlying issue more precisely.

The follow-up conclusion explicitly stated:

> No ranking was logically forced by this data alone.

To prefer a particular representation, the researcher must introduce an additional asymmetry, such as computational cost, error magnitude, edit locality, robustness, persistence, resource availability, or physical constraints.

### **What these experiments actually demonstrate**

Observational context and admissible interventions can refine equivalence classes that appear identical under a narrower definition of behavior.

They do **not** establish:

- A new learning mechanism.
- An experimentally demonstrated form of emergent intelligence.
- An intrinsic preference ordering between equivalent representations.
- An evolutionary theory of neural representations.
- A general foundation for intelligence.

The finite-field experiment is an exact mathematical construction rather than an ordinary trained neural network.

This distinction is essential to preserving the scientific integrity of the thread.

## **9.3 Relevance to other research**

Meta-selection provides a possible conceptual vocabulary for discussing representational choices, interpretability, neural interventions, compression, and search-space transformations.

However, its foundational claims remain independent from the more practical questions investigated by λ-Tool, parallel thinking, or conceptual compression.

A future LLM should not present the meta-selection hypothesis as an established explanation for why those architectures would succeed.

# **10. Mechanistic interpretability and AI safety**

## **10.1 Latent trajectories as predictors of misalignment**

**Date:** October 5, 2026\
**Status:** Original research intuition, subsequently developed into an experimental proposal.

Inspired by research into emotion vectors in language models, the researcher considered mapping internal conceptual or emotional trajectories during reasoning.

The initial discussion included potential applications to positivity journaling and, more importantly for AI safety, identifying when a model's internal computational trajectory is becoming associated with misaligned behavior.

The proposal is to examine the evolution of representations, not merely their values at a single point.

For an internal trajectory:

\\[ H=(h_1,h_2,\ldots,h_T) \\]

The objective would be to estimate:

\\[ p(\mathrm{misalignment}\mid H\_{1:t}) \\]

Before a potentially misaligned external action occurs.

Benign trajectory

Risk-associated trajectory

A previously suggested research framing was **Latent Dynamics of Misalignment**.

### **Potential research contribution**

Instead of using a static activation classifier or monitoring only the external text generated by an LLM, investigate whether the temporal structure of internal computation contains additional predictive information.

Potential features include movement along concept directions, transitions between latent states, persistence of particular activation patterns, and changes in the trajectory over successive reasoning steps.

The evaluation should compare trajectory-based predictors against static activation probes, text-based monitoring, and simple statistical baselines.

Causal interventions could test whether modifying the detected trajectory influences the eventual behavior.

### **Critical caveats**

A model's internal representation of an emotion or concept does not establish that the model experiences that emotion.

Risk-associated activation patterns might also reflect benign discussion of harmful behavior rather than an intention to perform it.

The hypothesis that trajectories are more difficult to conceal than static representations was discussed, but it has not been demonstrated.

The researcher is interested in this as a genuine mechanistic interpretability and AI-safety contribution rather than merely constructing another output classifier.

## **10.2 Security engineering and prior generative AI research**

Other previously mentioned technical projects include LLM safety evaluation libraries, agentic-memory systems, a Sakana AI CTM fork, a nanoGPT fork, and a custom NEAT implementation.

The exact methods and results of these earlier projects were not recovered in sufficient detail to provide a reliable technical account.

The security engineering background is particularly relevant to threat modeling agentic systems, designing enforceable operational constraints, evaluating robustness, and distinguishing statistical assurances from formal guarantees.

## **10.3 Intelligence and AI-induced psychological feedback loops**

**Date:** October 28, 2026\
**Status:** Essay idea / speculative social hypothesis.

The researcher considered writing an article tentatively framed around:

> Why smarter people are more likely to get AI psychosis.

This should be treated as a provocative research question rather than an established empirical association between intelligence and psychosis.

One potential underlying hypothesis is that sophisticated abstract reasoning and pattern construction could interact with an LLM's tendency to accommodate, elaborate, or reinforce a user's ideas.

Possible mechanisms worth investigating include recursive reinforcement, increasingly elaborate shared abstractions, anthropomorphism, confirmation bias, and erosion of external epistemic checks.

However, intelligence may also improve critical thinking and resistance to unsupported claims. The relationship cannot be assumed to be unidirectional.

The original discussion was not recovered in enough detail to confidently attribute specific psychological mechanisms to the researcher.

No empirical evidence was recovered supporting the headline claim.

# **11. Alternative computing substrates**

## **11.1 Deep learning for the branching problem in photonic computing**

**Date:** October 28, 2026\
**Status:** Early speculative research idea.

The researcher proposed using deep learning to address the branching problem in photonic computing.

Photonic hardware is attractive for certain highly parallel mathematical operations, particularly linear transformations. Conditional computation, nonlinear control flow, routing, and state management can be more difficult depending on the physical architecture.

The recoverable proposal is that a learned computational mechanism might help address branching without requiring a conventional implementation of every digital conditional operation.

Possible research directions include learned optical routing, differentiable branch selection, or transforming computation into a form that is more compatible with photonic execution.

These are possible interpretations, not recovered implementation decisions.

The exact hardware model, branching operation, and training objective remain unspecified.

## **11.2 Related interest in speculative computation outside LLMs**

The researcher has also explored speculative branching in real-time audio processing, particularly in discussions about GPU audio computation, latency, Linux real-time kernels, and dedicated computational resources.

This is not directly an LLM research project, but it reflects a broader interest in anticipating future computation, reducing sequential latency, and restructuring workloads to exploit parallel hardware.

# **12. Adjacent interdisciplinary research**

## **12.1 Type theory for rhythm and harmony**

**Date:** October 13, 2026.

The researcher is interested in applying the same possibility-space restriction philosophy used in formal LLM reasoning to music.

The objective is not simply to encode conventional harmonic or rhythmic transformations into a formal system.

Instead, the researcher wants to creatively constrain the space of possible musical structures in order to explore its boundaries.

The researcher specifically argued that rhythm may be underexplored because conventional research and composition often prioritize human playability or explicit comprehension.

Rhythm can potentially be perceived and experienced without consciously understanding its generating structure.

This creates an interesting analogous question:

Can a formal system define a generative space whose outputs are perceptually meaningful while exceeding the structures that humans would ordinarily construct?

This is an interdisciplinary extension of the researcher's interest in typed generation and constrained possibility spaces.

## **12.2 Automated provenance and workflow capture**

**Date:** November 20, 2026.

The researcher considered a universal computer activity recording tool capable of operating across arbitrary applications, including IDEs, graphics software, video editors, spreadsheets, and document editors.

Rather than recording expensive continuous video, it would collect targeted screenshots and other evidence, organize that evidence, and provide a usable history of computer-based work.

Although primarily a product idea, it intersects with AI research involving agent memory, computer-use trajectories, structured evidence, multimodal workflow understanding, and provenance.

The stated product philosophy is to reduce friction for a universal problem rather than compete solely on technical sophistication.

## **12.3 Agentic products and applied AI**

Other applied AI discussions have involved MCP, Rust-based type safety, Tidyfish, WebLLM, enterprise software, clinic-oriented AI agents, and automated short-form content production.

These should be distinguished from the research portfolio. They may provide implementation environments or commercial applications for research, but they are not necessarily scientific contributions themselves.

# **13. Connections between research ideas**

The following is a thematic organization of the portfolio, not a proposal to combine every mechanism.

Several recurring intellectual themes are apparent.

**Admissibility versus probability.** Instead of merely increasing the probability of desirable actions, change which actions are representable. This appears in λ-Tool, Λ-Agent, typed decoding, and potentially learned semantic branch restriction.

**Reasoning versus representation.** A model's computation depends on how the problem is represented. This appears in meta-selection, kanji concept vectors, memory compression, and conceptual reasoning states.

**Meaning versus language.** Natural-language tokens may be a convenient communication interface without being the optimal internal computational representation. This appears in the two-model architecture, semantic-width compression, and conceptual reasoning.

**Temporal allocation of computation.** Different operations may require different amounts or frequencies of computation. This appears in CTM, speculative halting, adaptive depth, and parallel reasoning.

**Observation versus intervention.** Behaviorally similar systems may possess different intervention properties. This appears in meta-selection, mechanistic interpretability, neuron activation analysis, and AI safety.

**Formal guarantees versus learned heuristics.** Formal systems can establish admissibility and invariants, while neural systems can perform ranking, invention, abstraction, and flexible search.

The most persistent common theme is the investigation of whether intelligence can be improved by **changing the structure of the space in which computation and selection occur**.

# **14. Research maturity and evidence**

A future LLM must distinguish levels of evidence in this portfolio.

| Project                       | What is supported                                              | What remains unsupported                              |
| ----------------------------- | -------------------------------------------------------------- | ----------------------------------------------------- |
| λ-Tool                        | Reported implementation, property tests, generation evaluation | Large-scale comparative superiority                   |
| Λ-Agent                       | Formal design, operational semantics and prototype discussions | Empirical superiority over conventional orchestration |
| Typed logical decoding        | Defined architectural motivation                               | General-purpose logical reasoning performance         |
| ATMS architecture             | Reasoning decomposition and architectural design               | Scalability and practical integration                 |
| Parallel semantic constraints | Original hypothesis and intended learned controller            | Effective training objective and performance          |
| CTM multi-ticker              | Architectural exploration and reported fork                    | Measured improvements                                 |
| Kanji concepts                | Defined experimental intuition                                 | Evidence of causal conceptual representations         |
| Semantic compression          | Architectural hypotheses                                       | Demonstrated compute savings at equal quality         |
| Two-model reasoner            | Defined separation of objectives                               | Reasoning efficiency and explanation fidelity         |
| Corpus conditioning           | Defined mechanism and use case                                 | Comparative adaptation performance                    |
| Memory compression            | Defined conceptual and temporal separation                     | Reliable compression and retrieval                    |
| Meta-selection                | Mathematical constructions and toy experiments                 | Foundational intelligence theory                      |
| Defattening                   | Speculative activation-based motivation                        | Defined and validated pruning method                  |
| Alternative learning          | Early complementary-computation intuition                      | Operational learning algorithm                        |
| Latent misalignment           | Experimental research proposal                                 | Reliable prediction or causal mitigation              |
| Photonic branching            | High-level idea                                                | Specific physical or computational implementation     |

# **15. Potential experimental roadmap**

This section is a newly synthesized research prioritization, not a previously agreed plan.

Given the researcher's limited compute resources, mathematical background, and interest in eventually working in a frontier AI research environment, several directions are particularly amenable to affordable falsifiable experiments.

## **01**

**λ-Tool and Λ-Agent**

Existing implementation and formal machinery provide a strong starting point. Establish meaningful baselines, isolate guarantees, and measure recovery behavior.

Low–moderate compute · Relatively mature

## **02**

**Learned parallel reasoning constraints**

Test whether an inexpensive learned branch controller reduces redundant reasoning and improves coverage at equal inference cost.

Moderate compute · High novelty uncertainty

## **03**

**Kanji concept vectors**

Train or probe a small model and test whether character-associated semantic directions generalize compositionally and causally.

Low compute · Clear experimental target

## **04**

**Speculative conceptual computation**

Evaluate meta-layer prediction and conditional skipping on a small byte-level model using enwik8.

Moderate compute · Clear efficiency metrics

## **05**

**Latent misalignment trajectories**

Determine whether trajectory features offer predictive value beyond static probes and output monitoring.

Low–moderate compute · Strong control requirements

## **06**

**Meta-selection**

Extend the existing exact constructions while introducing explicit, independently motivated selection asymmetries.

Very low compute · High foundational uncertainty

The corpus-conditioning proposal and conceptual memory mechanism could additionally serve as quick engineering experiments.

The complementary-learning and photonic branching ideas require more precise mathematical definitions before meaningful experimental prioritization is possible.

# **16. Chronological research history**

| Date                       | Research discussion                                                               |
| -------------------------- | --------------------------------------------------------------------------------- |
| July 21, 2025              | CTM heterogeneous clocks; nanoGPT and enwik8 benchmarking                         |
| September 2025             | MCP and Rust type safety; earlier AI research portfolio                           |
| January 13, 2026           | Typed lambda calculus for agent orchestration                                     |
| February 11, 2026          | λ-Tool submission and reported experimental results                               |
| March 2026                 | λ-Tool positioning relative to existing agent systems                             |
| September 25, 2026         | Typed-token gating, formal logical decoding, ATMS, System One ranking             |
| October 5, 2026            | Corpus-conditioned inference; emotion vectors and misalignment trajectories       |
| October 13, 2026           | Conceptual memory compression, independent recency, type theory for music         |
| October 15, 2026           | Meta-selection, observational equivalence, representation experiments             |
| October 17, 2026           | Kanji concept vectors and conceptual language modeling                            |
| October 24, 2026           | Separate compact reasoner and explanation models                                  |
| October 28, 2026           | Semantic depth, semantic width, speculative conceptualization, photonic branching |
| Late October–November 2026 | Defattening, complementary learning, alternative computational mechanisms         |
| November 18, 2026          | Learned conceptual restrictions for parallel thinking                             |
| November 20, 2026          | Universal workflow provenance and adjacent agentic product ideas                  |

# **17. Instructions for an LLM continuing this research**

The following section can be used directly as standing instructions alongside the research context above.

You are acting as a technical research collaborator to an independent researcher investigating alternative AI architectures, formal reasoning, mechanistic interpretability, and computational efficiency.

The researcher has several independent research programs. Do not assume that superficially related ideas should be combined into one architecture.

When discussing a research proposal:

1. Reconstruct its strongest precise formulation before criticizing it.
2. Identify the actual hypothesis and distinguish it from implementation choices.
3. Distinguish the researcher's original contributions from your own suggested extensions.
4. Investigate relevant existing literature and prior art before making novelty claims.
5. Do not confuse a proposed mechanism, mathematical construction, toy experiment, or anecdotal result with empirical validation.
6. Identify counterexamples, confounders, computational bottlenecks, and assumptions.
7. Seek the smallest meaningful experiment that could falsify the central hypothesis.
8. Prefer experiments that can be conducted on small models or with limited compute.
9. Preserve mathematical precision. Use formal definitions, equations, and operational semantics where appropriate.
10. Do not substitute generic prompting or conventional multi-agent workflows for proposals concerning architectural or representational changes.
11. Take speculative ideas seriously without treating them as established scientific findings.
12. Avoid excessive praise, premature declarations of novelty, and ungrounded comparisons with frontier research.
13. Maintain continuity with previous research discussions rather than repeatedly rediscovering or reintroducing the same elementary concepts.
14. When a previous idea is underspecified, explicitly identify the missing definition instead of inventing a completed theory.
15. Preserve the distinction between symbolic constraints, learned constraints, latent representations, and observable behavior.

The researcher's recurring interest is in whether intelligence can be improved by restructuring the computational possibility space, rather than exclusively improving statistical selection within an existing space.

However, this is an organizing intellectual theme, not a claim that every research project is an instance of a single established theory.

The objective of collaboration is to develop rigorous, independently testable scientific contributions, eventually producing implementations, experiments, formal results, and publishable research.

# **18. Highly compressed context for limited-context LLMs**

If the full research history is too large for a particular model, the following captures the essential technical context.

Sarthak Shah (matchcase) is an independent researcher with an MSc in Mathematics. Interested in frontier AI research, alternative reasoning architectures, formal methods, interpretability, and computational efficiency. Prefers technical, literature-grounded discussion and independently falsifiable hypotheses. Avoid premature amalgamation of ideas.

RESEARCH PORTFOLIO:

1. λ-Tool: Restricted, explicitly typed OCaml DSL/IR for safe LLM tool composition. Exhaustive Result handling, row typing, linear WriteToken semantics, bounded termination. Reported \~2,350 LOC, 120,000 property tests across 12 properties with zero counterexamples, 92/96 valid generations, correct execution of all type-checked programs. Large-scale superiority over Agentica/PTC/BAML not established.
2. Λ-Agent: Apply typed lambda calculus to agent orchestration itself, not just tool calling. Agents as typed constants, higher-order composition, non-Turing-complete restricted object language, parallel evaluation. Failure produces recoverable stuck terms; Architect performs type-preserving subterm replacement while preserving computed state. Oracle Architect for evaluation. Post-ReAct narrative: Loop → Script → Term.
3. Formal logical decoding: Gate generation using type/logic admissibility so targeted reasoning errors become unrepresentable. Combine with ATMS and roughly 10–20 expert-system formalisms through weak shared reasoning IR. Deduce (formal kernel), choose (System One/ranker), invent (generative LM). Lazy materialization, nogood pruning, epistemic alternatives, parallel scheduling.
4. Parallel thinking (Nov 18, 2026): Use a learned neural controller to constrain embedding/conceptual sequences emitted by simultaneous reasoning branches, reducing conceptual overlap and redundant reasoning. Hypothesis: up to N complementary branches improve reasoning speed and quality until diminishing returns. Not merely diverse prompting or post-hoc clustering.
5. CTM: Explore heterogeneous internal clocks/tickers for fast and slow computation. Three-band periods 1/4/16 previously discussed. CTM and nanoGPT forks; enwik8 low-compute architecture benchmarking.
6. Kanji concept vectors: Learn conceptual representations associated with individual kanji using compounds containing them. Inspired by Anthropic emotion vectors. Probe causal effects on kanji generation using small LLMs; investigate Japanese vs English conceptual prediction.
7. Semantic computation: Semantic depth skipping when conceptualization stabilizes; semantic width compression of multiple token representations into fewer latent concepts. Speculatively halt conceptualization by training meta-layers to predict later meta-layer representations. enwik8 as potential benchmark.
8. Separate reasoner/explainer: RL-trained reasoner optimizes correctness and compact internal reasoning blocks, without optimizing human-readable explanation. A second model explains traces. Evaluate computation savings and explanation faithfulness.
9. Memory: Attention-based conceptual memory compression. Similar concept vectors consolidated while recency remains an independent/orthogonal attention variable.
10. Corpus-conditioned prediction: Frozen autoregressive model with corpus-derived next-token/bigram statistics modifying logits or admissibility. Corpus updates must not require retraining.
11. Meta-selection: Investigate selection over representations, observational contexts, and effective search spaces rather than merely selecting within fixed spaces. Toy experiments compare functionally equivalent networks h=Q ReLU(x), readout Q^-1, under ablations, feature edits, robustness, and locality. Follow-up exact finite-field construction establishes distinguishability under interventions but no intrinsic ranking absent additional asymmetries. Not a demonstrated intelligence theory.
12. Defattening: Compare neuron activations during correct vs incorrect predictions in small LLMs, potentially use differences for post-training compression or modification. Mechanism underspecified.
13. Alternative learning: Speculative idea to compute what a layer isn't as a route toward more efficient learning without conventional backpropagation. Exact mathematical definition not recovered.
14. AI safety: Use latent concept/emotion trajectories during reasoning to predict later misaligned behavior. Compare temporal trajectories against static probes and text monitors; causal interventions. No demonstrated superiority.
15. Photonic computing: Early hypothesis that deep learning could help solve photonic branching/control-flow difficulties. Hardware model and mechanism unspecified.
16. Adjacent ideas: Type theory for creative constraints in rhythm/harmony; AI-induced epistemic feedback and possible interaction with abstract reasoning ability; structured computer workflow provenance; typed MCP; agentic memory.

COMMON THEME: Improve intelligence by restructuring admissible actions, representations, computational allocation, epistemic states, and search spaces rather than merely scaling probabilistic autoregression.

Treat all proposals as independent research directions unless integration is explicitly justified. Preserve evidence status, do not invent experimental results, and prioritize rigorous low-compute experiments and meaningful comparisons to existing literature.

## **My assessment of the research portfolio**

Looking across these conversations, I count approximately **18 substantive research threads**, depending on whether closely related architectural ideas are grouped together.

What stands out is that your research is not primarily about conventional LLM applications. Much of it repeatedly returns to four fundamental questions:

- What should an intelligent system be allowed to compute?
- In what representation should it perform that computation?
- How should computation be allocated across time and parallel processes?
- What makes one computational or representational structure preferable to another?

Your strongest existing engineering result is λ-Tool. Your most developed formal research direction is the typed reasoning and orchestration family. Your more distinctive recent neural architecture hypothesis is learned conceptual restriction of parallel thinking branches. The meta-selection work is your most abstract foundational direction.

Those are assessments of maturity and intellectual direction, not verified claims of research novelty.

**Limitations of this reconstruction:** I recovered substantial material across earlier conversations, research correspondence, and experimental records, but not every historical transcript. The complementary-learning, defattening, photonic branching, earlier AI security research, and psychological-feedback discussions have less recoverable detail than the other projects. I have deliberately left those underspecified rather than inventing mechanisms or results. The illustrative equations, diagrams, experimental suggestions, and prioritization introduced in this summary are my reconstructions or extensions, not necessarily formulations you previously endorsed.
