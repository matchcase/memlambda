(** SQL template scanner (SPEC §4.2.7).

    The single shared implementation of `?:Position` slot scanning for
    template literals typed [String<sink=SQL[Template]>]. Consumed by
    both [Typing] (compile-time slot extraction, static sharpening,
    parse-error elaboration) and [Eval] (dynamic slot checking and
    fragment substitution for templates that flow through let bindings).
    Keeping the scanner here guarantees the typer and the evaluator
    agree on the template grammar. *)

(** A parsed template body: literal text interleaved with typed slots,
    in source order. Concatenating the [Text] pieces and the canonical
    [?:Name] spelling of each [Slot] reproduces the original body. *)
type piece =
  | Text of string                  (** literal SQL text, copied verbatim *)
  | Slot of Refine.sink_position    (** a [?:Position] hole *)

(** [parse body] scans [body] for `?:Position` slots. The recognized
    position names are exactly the five fragment positions:
    [Literal], [Identifier], [Keyword], [NumericLiteral], [LikePattern].
    Longest name wins ([?:NumericLiteral] is not [?:Numeric] + text) and
    a slot name must end at a non-identifier character. Returns the
    interleaved piece list, or [Error msg] on an unknown slot name. *)
val parse : string -> (piece list, string) result

(** [slots pieces] is the slot vector of a parsed template, in order. *)
val slots : piece list -> Refine.sink_position list

(** [substitute pieces frags] rebuilds the template with each slot
    replaced by the corresponding fragment string, in order. The
    position component of each pair is ignored (callers have already
    verified the per-position match); if [frags] is shorter than the
    slot vector (callers verify arity, so this is defensive) the
    remaining slots are emitted back as their canonical [?:Name] text. *)
val substitute : piece list -> (Refine.sink_position * string) list -> string
