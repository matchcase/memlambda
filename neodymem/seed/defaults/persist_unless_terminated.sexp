;; §22.2: persist_unless_terminated
;;
;; The Event Calculus frame default surfaced as a Reiter default for
;; uniformity (§6.1 + §22.2 prose).  Read: "if a fluent f was Init'd by
;; some event and no Terminate event for f has been observed since,
;; assume f still holds."
;;
;; The actual EC frame check (§6.3 holds_at) does not need this default
;; to fire; it's the ground-truth backstop and is computed by walking
;; events.  This Reiter form exists so default-aware reasoners and
;; chaining (§23.3) have a uniform surface.
(default
  (def_id "persist_unless_terminated")
  (name "PersistUnlessTerminated")
  (prereq        (q-holds (Initiates ?e ?f ?t)))
  (justification (q-neg (q-exists (Terminates ?e2 ?f ?t2))))
  (consequent    (init (HoldsAt ?f now)))
  (scope global)
  (parameters))
