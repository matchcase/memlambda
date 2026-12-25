(* Lexer for λ-Tool *)

{
open Parser

exception LexError of string

let keyword_table = Hashtbl.create 32
let () = List.iter (fun (kw, tok) -> Hashtbl.add keyword_table kw tok)
  [ "let", LET
  ; "in", IN
  ; "fn", FN
  ; "tool", TOOL
  ; "exec", EXEC
  ; "match", MATCH
  ; "Ok", OK
  ; "Err", ERR
  ; "map", MAP
  ; "filter", FILTER
  ; "fold", FOLD
  ; "traverse", TRAVERSE
  ; "use", USE
  ; "if", IF
  ; "then", THEN
  ; "else", ELSE
  ; "true", TRUE
  ; "false", FALSE
  ; "Unit", TUNIT
  ; "Bool", TBOOL
  ; "Int", TINT
  ; "String", TSTRING
  ; "List", TLIST
  ; "Result", TRESULT
  ; "Linear", TLINEAR
  ; "Pure", PURE
  ; "Read", READ
  ; "Write", WRITE
  ; "Network", NETWORK
  ; "len", LEN
  ; "length", LENGTH
  ; "pat", PAT
  ; "brand", BRAND
  ; "coercion", COERCION
  ; "sanitizer", SANITIZER
  ; "trusted", TRUSTED
  ; "trusted_source", TRUSTED_SOURCE
  ; "from", FROM
  ; "env", ENV
  ; "file", FILE
  ; "via", VIA
  ; "sink", SINK
  ; "raw", RAW
  ; "plaintext", PLAINTEXT
  ; "Fragment", FRAGMENT
  (* SQL template combinators (SPEC §4.2.7) *)
  ; "SqlFragment", TSQLFRAGMENT
  ; "sql_lit_frag", SQL_LIT_FRAG
  ; "sql_ident_frag", SQL_IDENT_FRAG
  ; "sql_keyword_frag", SQL_KEYWORD_FRAG
  ; "sql_numlit_frag", SQL_NUMLIT_FRAG
  ; "sql_like_frag", SQL_LIKE_FRAG
  ; "template_sql", TEMPLATE_SQL
  ; "dangerously_assert_sink", DANGEROUSLY_ASSERT_SINK
  ]

(* Diagnostics must stay valid UTF-8: a non-ASCII byte printed with %c is a
   partial code point and breaks JSON-encoded errors. *)
let show_byte c =
  let n = Char.code c in
  if n >= 0x20 && n < 0x7f then Printf.sprintf "'%c'" c
  else Printf.sprintf "byte 0x%02X" n

let process_escapes s =
  let buf = Buffer.create (String.length s) in
  let len = String.length s in
  let rec go i =
    if i >= len then Buffer.contents buf
    else if s.[i] = '\\' && i + 1 < len then begin
      (match s.[i+1] with
       | 'n' -> Buffer.add_char buf '\n'
       | 't' -> Buffer.add_char buf '\t'
       | '\\' -> Buffer.add_char buf '\\'
       | '"' -> Buffer.add_char buf '"'
       | c -> Buffer.add_char buf '\\'; Buffer.add_char buf c);
      go (i + 2)
    end else begin
      Buffer.add_char buf s.[i];
      go (i + 1)
    end
  in
  go 0

}

let digit = ['0'-'9']
let alpha = ['a'-'z' 'A'-'Z']
let ident = (alpha | '_') (alpha | digit | '_' | '\'')*
let whitespace = [' ' '\t']+
let newline = '\r' | '\n' | "\r\n"

rule token = parse
  | whitespace    { token lexbuf }
  | newline       { Lexing.new_line lexbuf; token lexbuf }
  | "//" [^ '\n']* { token lexbuf }  (* Line comments *)
  | "(*"          { comment lexbuf; token lexbuf }  (* Block comments *)

  (* Punctuation *)
  | '('           { LPAREN }
  | ')'           { RPAREN }
  | '{'           { LBRACE }
  | '}'           { RBRACE }
  | '['           { LBRACKET }
  | ']'           { RBRACKET }
  | ','           { COMMA }
  | '.'           { DOT }
  | ':'           { COLON }
  | ';'           { SEMI }
  | '='           { EQ }
  | "->"          { ARROW }
  | "-{"          { EFFARROW_L }
  | "}->"         { EFFARROW_R }
  | "=>"          { FATARROW }
  | ".."          { DOTDOT }
  | '|'           { PIPE }
  | '!'           { BANG }
  | '<'           { LANGLE }
  | '>'           { RANGLE }

  (* Arithmetic and comparison operators *)
  | '+'           { PLUS }
  | '-'           { MINUS }
  | '*'           { STAR }
  | '/'           { SLASH }
  | "=="          { EQEQ }
  | "!="          { NEQ }
  | "<="          { LE }
  | ">="          { GE }
  | "&&"          { AND }
  | "||"          { OR }

  (* Literals *)
  | digit+ as n   { match int_of_string_opt n with
                     | Some i -> INT i
                     | None -> raise (LexError ("Integer literal overflow: " ^ n)) }
  | '"' ([^ '"' '\\'] | '\\' _)* '"' as s
    { STRING (process_escapes (String.sub s 1 (String.length s - 2))) }

  (* Identifiers and keywords *)
  | ident as id   {
      match Hashtbl.find_opt keyword_table id with
      | Some tok -> tok
      | None -> IDENT id
    }

  | eof           { EOF }
  | _ as c        { raise (LexError (Printf.sprintf "Unexpected character: %s" (show_byte c))) }

and comment = parse
  | "*)"          { () }
  | "(*"          { comment lexbuf; comment lexbuf }
  | newline       { Lexing.new_line lexbuf; comment lexbuf }
  | _             { comment lexbuf }
  | eof           { raise (LexError "Unterminated comment") }
