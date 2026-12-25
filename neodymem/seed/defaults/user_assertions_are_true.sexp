;; §22.2: user_assertions_are_true
;;
;; "If a User_assertion-tagged belief enters the substrate and we have
;;  no evidence to the contrary, treat it as true."
;;
;; This default is *almost* tautological under I-ATMS-3
;; (User_assertion-tagged aids land in Real focus directly).  Its role
;; is to provide an uniform surface for retraction / belief revision:
;; when a later fact contradicts the assertion, the framework can drop
;; the default's assumption rather than reasoning about
;; User_assertion's untouchability.
(default
  (def_id "user_assertions_are_true")
  (name "UserAssertionsAreTrue")
  (prereq        (q-holds (UserAssertion ?bid)))
  (justification (q-neg (q-exists (ContradictedBy ?bid ?other))))
  (consequent    (init (Holds ?bid)))
  (scope global)
  (parameters))
