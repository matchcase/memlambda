(* §22.4: Minimal S-expression reader for ontology/top.dl.

   Hand-rolled (rather than reusing sexplib's parser) because the
   loader must produce precise locations on syntax errors at boot
   time and we want zero runtime alloc cost on the happy path.  Form:

     atom    ::= [^()\s;]+
     sexp    ::= atom | "(" sexp* ")"
     comment ::= ";" .* "\n"     (line comment)

   Whitespace separates atoms; comments are stripped before parsing. *)

type sexp = SAtom of string | SList of sexp list

exception Parse_error of { line : int; col : int; msg : string }

let parse_string (input : string) : sexp list =
  let len = String.length input in
  let pos = ref 0 in
  let line = ref 1 in
  let col  = ref 1 in
  let advance () =
    if !pos < len then begin
      (if input.[!pos] = '\n' then (incr line; col := 1)
       else incr col);
      incr pos
    end
  in
  let skip_ws_and_comments () =
    let cont = ref true in
    while !cont && !pos < len do
      let c = input.[!pos] in
      if c = ' ' || c = '\t' || c = '\n' || c = '\r' then advance ()
      else if c = ';' then
        while !pos < len && input.[!pos] <> '\n' do advance () done
      else cont := false
    done
  in
  let read_atom () =
    let start = !pos in
    while !pos < len &&
          (let c = input.[!pos] in
           c <> '(' && c <> ')' && c <> ' ' && c <> '\t' &&
           c <> '\n' && c <> '\r' && c <> ';')
    do advance () done;
    if !pos = start then
      raise (Parse_error { line = !line; col = !col; msg = "empty atom" });
    String.sub input start (!pos - start)
  in
  let rec read_one () =
    skip_ws_and_comments ();
    if !pos >= len then
      raise (Parse_error { line = !line; col = !col; msg = "eof in expr" });
    let c = input.[!pos] in
    if c = '(' then begin
      advance ();
      let items = ref [] in
      let stop = ref false in
      while not !stop do
        skip_ws_and_comments ();
        if !pos >= len then
          raise (Parse_error { line = !line; col = !col; msg = "unterminated list" })
        else if input.[!pos] = ')' then (advance (); stop := true)
        else items := read_one () :: !items
      done;
      SList (List.rev !items)
    end
    else if c = ')' then
      raise (Parse_error { line = !line; col = !col; msg = "unexpected )" })
    else SAtom (read_atom ())
  in
  let out = ref [] in
  let rec loop () =
    skip_ws_and_comments ();
    if !pos >= len then ()
    else begin out := read_one () :: !out; loop () end
  in
  loop ();
  List.rev !out

let to_string sx =
  let buf = Buffer.create 64 in
  let rec go = function
    | SAtom s -> Buffer.add_string buf s
    | SList xs ->
        Buffer.add_char buf '(';
        List.iteri (fun i x ->
          if i > 0 then Buffer.add_char buf ' ';
          go x) xs;
        Buffer.add_char buf ')'
  in
  go sx;
  Buffer.contents buf
