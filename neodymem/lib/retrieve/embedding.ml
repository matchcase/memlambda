(* §12.1: Embedding model wiring.

   The substrate is parametric in the embedding function: the active
   embedder is held in the mutable [embed] ref and is consulted by
   *both* the index path ([Ann.add ~vector:(!embed text)]) and the
   query path ([Ann.recall] → [!embed query]).  Keeping a single ref
   is deliberate: an earlier bug had the read path and the write path
   reaching different embedders, so cosine compared vectors from two
   incompatible spaces.  Everything that embeds (indexing, querying,
   replay re-index) dereferences this one ref.

   {1 The default: a deterministic lexical embedder}

   The default is [Lexical.embed] (see the [Lexical] module below):
   a deterministic feature-hashing lexical embedder.  It is *not*
   semantic; it captures lexical (vocabulary / surface-form) overlap,
   not meaning.  Two texts that share words/character-shape land near
   each other in cosine space; vocabulary-disjoint texts land far
   apart.  It needs no network and is byte-stable for a given build,
   so retrieval ranking is reproducible in tests and in replay.

   Design (see [Lexical]):
     - dim = 256
     - features per text: word unigrams + word bigrams + intra-word
       character trigrams
     - each feature string is hashed (FNV-1a, 64-bit, build-stable)
       into one of [dim] buckets, sign chosen by a hash bit to reduce
       collision bias, accumulated with TF (term-frequency) weight
     - the resulting vector is L2-normalized (unit norm), so cosine
       similarity reduces to the dot product

   {1 Swapping in a real model}

   To plug a real embedding model (e.g. text-embedding-3-small over
   HTTP), implement the [Embedder] module type and install it at
   daemon startup with [set_embedder M.embed].  Real-model wiring
   (HTTP client + retry + sidecar pre-warm) is per §20.2
   deployment-shaped work; the production override happens at startup.
   Any replacement MUST be deterministic for a fixed input if replay
   re-index is to reproduce nearest neighbours, and MUST embed queries
   and documents in the same space.

   {1 The legacy hash-mock}

   [mock] is the historical Hashtbl.hash-of-the-whole-string vector.
   It is *not* the default any more; it is retained only so the
   existing M3/M4 unit tests that explicitly call [reset_to_mock]
   keep their original, intentionally non-lexical behaviour (two
   texts sharing every word but one get unrelated vectors).  Never
   persist [mock] vectors to LMDB or any on-disk store: Hashtbl.hash
   is documented unstable across OCaml major versions and word sizes,
   so a compiler upgrade would silently reshuffle every entry. *)

type t = float array

(* {1 Embedder interface}

   The pluggable surface.  An embedder is just a (deterministic)
   string → unit-norm vector of fixed dimension. *)
module type Embedder = sig
  (** Fixed output dimension; every vector [embed] returns has this
      length.  The Ann index pins its dimension to the first vector
      it sees, so all embedders feeding one index must agree. *)
  val dim : int

  (** [embed text] is the vector for [text].  Required to be a pure
      deterministic function of [text] (same input ⇒ byte-identical
      output) so replay re-index reproduces nearest neighbours. *)
  val embed : string -> t
end

(* {1 Lexical feature-hashing embedder}

   Deterministic, network-free, build-stable.  Captures lexical
   overlap (shared words, word pairs, and character shape) rather
   than semantics. *)
module Lexical : Embedder = struct
  let dim = 256

  (* FNV-1a, 64-bit.  Chosen over Hashtbl.hash because it is a fixed,
     specified algorithm: identical bytes hash to the same value on
     every platform / compiler version, which is what makes the
     vectors safe to persist and to reproduce on replay.  Computed in
     native [int] (63-bit on 64-bit OCaml); we only ever consume the
     low bits via [land], so the missing top bit is irrelevant. *)
  let fnv1a (s : string) : int =
    let prime = 0x100000001b3 in
    (* FNV-1a 64-bit offset basis is 0xcbf29ce484222325, which exceeds
       OCaml's 63-bit native int.  We use it modulo 2^62 (the low 62
       bits) as the seed; FNV's constants only govern distribution, not
       correctness, and truncating the seed keeps the hash deterministic
       and build-stable while staying within [int]. *)
    let offset = 0xbf29ce484222325 in
    let h = ref offset in
    for i = 0 to String.length s - 1 do
      h := (!h lxor Char.code s.[i]) * prime
    done;
    !h

  (* A feature string → (bucket, sign).  Two independent hash bits:
     the value mod [dim] selects the bucket; a separate bit selects
     the sign (±1) so that distinct features colliding in the same
     bucket tend to cancel rather than always reinforce; the
     standard signed feature-hashing trick (Weinberger et al. 2009)
     to keep the hashed dot-product an unbiased estimate. *)
  let feature_slot (feature : string) : int * float =
    let h = fnv1a feature in
    let bucket = (h land max_int) mod dim in
    (* use a high-ish bit for the sign so it is ~independent of the
       low bits that pick the bucket *)
    let sign = if (h lsr 33) land 1 = 0 then 1.0 else -1.0 in
    (bucket, sign)

  let is_alnum c =
    (c >= 'a' && c <= 'z')
    || (c >= 'A' && c <= 'Z')
    || (c >= '0' && c <= '9')

  (* Lowercase + tokenize on runs of non-alphanumeric characters.
     ASCII-lowercase only: sufficient for the lexical-overlap
     contract and keeps the function pure / dependency-free. *)
  let tokenize (text : string) : string list =
    let n = String.length text in
    let buf = Buffer.create 16 in
    let toks = ref [] in
    let flush () =
      if Buffer.length buf > 0 then begin
        toks := Buffer.contents buf :: !toks;
        Buffer.clear buf
      end
    in
    for i = 0 to n - 1 do
      let c = text.[i] in
      if is_alnum c then Buffer.add_char buf (Char.lowercase_ascii c)
      else flush ()
    done;
    flush ();
    List.rev !toks

  (* Intra-word character trigrams.  A word shorter than 3 chars
     contributes itself as a single (degenerate) trigram so short
     tokens still register character-shape features.  Trigrams are
     namespaced ("c3:") so they never collide with unigram/bigram
     feature names that happen to be byte-equal. *)
  let char_trigrams (word : string) : string list =
    let len = String.length word in
    if len < 3 then [ "c3:" ^ word ]
    else begin
      let acc = ref [] in
      for i = 0 to len - 3 do
        acc := ("c3:" ^ String.sub word i 3) :: !acc
      done;
      List.rev !acc
    end

  (* Build the full multiset of feature strings for a text:
       - unigrams:  "u:<word>"
       - bigrams:   "b:<word_i>_<word_{i+1}>"
       - trigrams:  "c3:<3 chars within a word>"
     Returned as a flat list (duplicates kept) so accumulation below
     yields term-frequency weighting naturally. *)
  let features (text : string) : string list =
    let words = tokenize text in
    let unigrams = List.map (fun w -> "u:" ^ w) words in
    let rec bigrams = function
      | a :: (b :: _ as rest) -> ("b:" ^ a ^ "_" ^ b) :: bigrams rest
      | _ -> []
    in
    let trigrams = List.concat_map char_trigrams words in
    List.concat [ unigrams; bigrams words; trigrams ]

  let embed (text : string) : t =
    let v = Array.make dim 0.0 in
    (* TF weighting: each feature occurrence adds its signed unit to
       its bucket, so a feature appearing k times contributes weight
       proportional to k. *)
    List.iter (fun feature ->
      let bucket, sign = feature_slot feature in
      v.(bucket) <- v.(bucket) +. sign)
      (features text);
    (* L2-normalize to unit length so cosine = dot product and so
       longer texts are not penalised purely for length.  The empty /
       feature-less text maps to the zero vector (no normalization
       possible); Ann.cosine already treats the zero vector as
       similarity 0.0. *)
    let norm =
      let s = ref 0.0 in
      Array.iter (fun x -> s := !s +. (x *. x)) v;
      sqrt !s
    in
    if norm > 0.0 then
      for i = 0 to dim - 1 do
        v.(i) <- v.(i) /. norm
      done;
    v
end

(* {1 Legacy hash-mock}; retained for tests that explicitly opt in
   via [reset_to_mock].  Not the default; not lexical; never persist. *)
let mock_dim = 64

let mock (text : string) : t =
  let h0 = Hashtbl.hash text in
  Array.init mock_dim (fun i ->
    let h = Hashtbl.hash (h0, i) in
    (* component scaled into [-0.5, 0.5) *)
    float_of_int (h land 0xffffff) /. 16777216.0 -. 0.5)

(* {1 Active embedder}

   Default = the lexical embedder.  Indexing, querying, and replay
   re-index all read this one ref. *)
let embed : (string -> t) ref = ref Lexical.embed

let set_embedder f = embed := f

(* Restore the lexical default. *)
let reset_to_default () = embed := Lexical.embed

(* Switch the active embedder to the legacy hash-mock.  Used by the
   M3/M4 unit tests that were written against mock semantics. *)
let reset_to_mock () = embed := mock

(* Dimension of the default (lexical) embedder, for callers/tests
   that want to assert vector shape without coupling to the literal. *)
let dim = Lexical.dim
