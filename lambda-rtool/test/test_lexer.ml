(** Lexer diagnostics must stay printable ASCII so JSON-encoded errors
    remain valid UTF-8 even when the input contains a multi-byte character. *)

let test_non_ascii_byte_is_escaped () =
  match Lambda_rtool.parse_string "\xe2\x8a\xa5" with
  | Error msg ->
    Alcotest.(check bool) "diagnostic is ASCII" true
      (not (String.exists (fun c -> Char.code c >= 0x80) msg));
    Alcotest.(check string) "escaped byte"
      "Lexer error: Unexpected character: byte 0xE2" msg
  | Ok _ -> Alcotest.fail "expected the non-ASCII byte to be rejected"

let () =
  Alcotest.run "lexer"
    [ ("diagnostics", [ Alcotest.test_case "non-ASCII byte" `Quick
                          test_non_ascii_byte_is_escaped ]) ]
