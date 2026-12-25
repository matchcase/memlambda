;; §22.2: tool_failure_is_transient
;;
;; "When a Tool_result reports failure, default to assuming the failure
;;  is transient (retry-eligible) unless we have evidence of a
;;  permanent classification."
;;
;; Drives the §13.1 retry_on_transient_error MOP's gating.
(default
  (def_id "tool_failure_is_transient")
  (name "ToolFailureIsTransient")
  (prereq        (q-holds (ToolResult ?call_id failed)))
  (justification (q-neg (q-holds (PermanentFailure ?call_id))))
  (consequent    (init (Transient ?call_id)))
  (scope global)
  (parameters
    (max_retries 3)))
