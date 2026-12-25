(** OpenAPI / JSON Schema → λ-RTool translator (SPEC §7.2).

    Mechanically translates JSON Schema constraints into λ-RTool surface
    syntax:
    - [enum] → Enum kind
    - [minimum]/[maximum] → Range kind
    - [minLength]/[maxLength]/[minItems]/[maxItems] → Length kind
    - [pattern] → Pattern kind (named library lookup; unmatched falls
      through to unrefined [String] with a warning)

    Brand and sink mappings are NOT auto-derived (no JSON Schema analog);
    every [String]-typed tool parameter is flagged in [sink_diagnostics]
    requiring deployer annotation. *)

(** A diagnostic emitted during translation. *)
type warning = {
  path : string;     (** JSON-pointer-ish location, e.g. "paths./users.post.parameters.0" *)
  message : string;
}

(** A flagged [String]-typed tool parameter that requires deployer
    annotation. The deployer must edit the emitted source to add
    [<sink=S>], [<raw>], or [<plaintext>]. *)
type sink_stub = {
  tool_name : string;
  parameter_path : string;
  reason : string;
}

(** Result of a successful translation. *)
type translated = {
  source : string;            (** λ-RTool surface syntax (tool decls). *)
  warnings : warning list;    (** Refinement-loss / unsupported-feature diagnostics. *)
  sink_stubs : sink_stub list;(** String parameters lacking sink annotation. *)
}

(** Translate an OpenAPI 3.x JSON document to λ-RTool source. The input
    is parsed JSON; YAML callers must convert first. *)
val translate : Yojson.Basic.t -> (translated, string) result
