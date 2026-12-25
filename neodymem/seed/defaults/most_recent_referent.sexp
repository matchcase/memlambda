;; §22.2: most_recent_referent
;;
;; "Bind a pronoun ?x of type ?type to whichever recently-mentioned
;;  referent ?candidate of the same type is most recent (within the
;;  recency_window_seconds parameter)."
;;
;; Loaded by Defaults.load_seed (M10 wiring); M5 ships the file as a
;; documented stub.  The query language matches §9.1's `query` ADT.
(default
  (def_id "most_recent_referent")
  (name "MostRecentReferent")
  (prereq        (q-exists (NLPronoun ?x ?type)))
  (justification (q-exists (RecentMention ?candidate ?type)))
  (consequent    (init (Bind ?x ?candidate)))
  (scope context)
  (parameters
    (recency_window_seconds 600.0)))
