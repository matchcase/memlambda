(* §16.7 Configuration surface: compile-time constants.

   Tunables in this file have mutability="compile-time" in the spec
   table (NEODYMEM.md:3252).  Changing them requires a rebuild;
   they are deliberately not surfaced through Config.t.

   Runtime-mutable and startup-flag tunables live in lib/config/. *)

(* §7.4: bound on consequents materialized per forget call.  Higher
   values increase forget latency (consequent enumeration is O(n)) but
   reduce the number of deferred-retract worker iterations.  Spec
   default 5_000 fits the §19.2 forget p99 budget. *)
let max_consequents_per_forget : int = 5_000

(* §7.4: bound on consequents flushed per commit retract.  Lower
   than [max_consequents_per_forget] because commit retracts run
   under a single write txn and a long retract starves writers. *)
let max_consequents_per_commit_retract : int = 500

(* §15.3: confidence floor for promotion via [strong] gating.  A
   hypothetical that commits with confidence below this threshold
   surfaces F_strong_threshold_unmet rather than promoting. *)
let strong_threshold : float = 0.8

(* §10.4: AMR parser confidence floor.  Below this, the extraction
   is rejected and the utterance round-trips back to the caller. *)
let amr_threshold : float = 0.6

(* §22.5: maximum TTL on time-bounded fluents.  Caller-supplied TTL
   is min'd with this; protects against accidental "100 years"
   typos on a memory_id. *)
let max_ttl_days : int = 90

(* §4.2: per-nanosecond seq counter ceiling.  After 65,535 events
   in the same nanosecond the next [Time.now ()] blocks for the next
   nanosecond; this is the per-ns event-count cap. *)
let seq_max : int = 65_535
