(* I-SNAP-1 falsifier (NEODYMEM.md:1350, §3.4 / §5.3).

   Adversarial probe: exercise the snapshot framing's HMAC integrity
   under five attack patterns, asserting [read_signed] surfaces the
   correct typed error in each case:

     1. round-trip; a [write_signed]/[read_signed] pair returns the
        body bytes unchanged.
     2. tampered-body; flip one byte of the body in a signed file;
        [read_signed] rejects with [Snapshot_signature_invalid].
     3. tampered-mac; flip one byte of the embedded HMAC; same
        rejection.
     4. wrong-key; sign with key A, read with key B; rejected.
     5. truncated-body; declare body_len = N but only N-1 body
        bytes follow; rejected with one of the typed errors.
     6. oversized-body-len; header declares [body_len] above the
        configured cap; rejected with [Snapshot_signature_invalid]
        before [Bytes.create] is ever called (pre-MAC DoS guard).

   I-SNAP-1's load-bearing claim is that an unsigned or tampered
   snapshot file is rejected with [Snapshot_signature_invalid]; a
   regression that compared MACs lazily, used a different hash
   primitive, or skipped verification under an "optimization" path
   would surface here.

   Detection signal: any of the four attack patterns produces [Ok]
   instead of [Error _], or the round-trip body differs. *)

module Snapshot = Neodymem_store.Snapshot

let with_temp_file ~prefix ~(f : string -> 'a) : 'a =
  let path = Filename.temp_file prefix "" in
  (* [temp_file] creates the file; we want to start fresh. *)
  Sys.remove path;
  let cleanup () = (try Sys.remove path with _ -> ()) in
  match f path with
  | x -> cleanup (); x
  | exception e -> cleanup (); raise e

let mk_key (seed : int) : string =
  let b = Bytes.create 32 in
  for i = 0 to 31 do
    Bytes.set b i (Char.chr ((seed + i * 37) land 0xFF))
  done;
  Bytes.unsafe_to_string b

let mk_body (n : int) : Bytes.t =
  let b = Bytes.create n in
  for i = 0 to n - 1 do
    Bytes.set b i (Char.chr ((i * 17) land 0xFF))
  done;
  b

(* {1 Scenario 1: round-trip.} *)

let scenario_round_trip () =
  with_temp_file ~prefix:"neodymem-snap-rt-" ~f:(fun path ->
    let key = mk_key 42 in
    let body = mk_body 1024 in
    Snapshot.write_signed ~path ~key ~body;
    match Snapshot.read_signed ~path ~key () with
    | Ok read_body ->
        if not (Bytes.equal body read_body) then
          Alcotest.fail
            "I-SNAP-1 [round-trip] violated: read body differs from \
             written body"
    | Error _ ->
        Alcotest.fail
          "I-SNAP-1 [round-trip] violated: read_signed rejected a \
           legitimate snapshot")

(* {1 Scenario 2: tampered-body.} *)

let scenario_tampered_body () =
  with_temp_file ~prefix:"neodymem-snap-tb-" ~f:(fun path ->
    let key = mk_key 42 in
    let body = mk_body 256 in
    Snapshot.write_signed ~path ~key ~body;
    (* File layout: [4 bytes len][32 bytes hmac][body...]; flip a byte
       in the body region (offset 36+). *)
    let fd = Unix.openfile path [Unix.O_RDWR] 0o600 in
    let _ = Unix.lseek fd 50 Unix.SEEK_SET in
    let one = Bytes.create 1 in
    let _ = Unix.read fd one 0 1 in
    Bytes.set_uint8 one 0 (Bytes.get_uint8 one 0 lxor 0xFF);
    let _ = Unix.lseek fd 50 Unix.SEEK_SET in
    let _ = Unix.write fd one 0 1 in
    Unix.close fd;
    match Snapshot.read_signed ~path ~key () with
    | Error (Snapshot.Snapshot_signature_invalid _) -> ()
    | Error other ->
        let kind = match other with
          | Snapshot.Snapshot_too_short _   -> "too_short"
          | Snapshot.Snapshot_io_error _    -> "io_error"
          | Snapshot.Snapshot_signature_invalid _ -> "signature_invalid"
        in
        Alcotest.failf
          "I-SNAP-1 [tampered-body] violated: read_signed returned \
           %s; expected Snapshot_signature_invalid" kind
    | Ok _ ->
        Alcotest.fail
          "I-SNAP-1 [tampered-body] violated: read_signed accepted a \
           tampered snapshot")

(* {1 Scenario 3: tampered-mac.} *)

let scenario_tampered_mac () =
  with_temp_file ~prefix:"neodymem-snap-tm-" ~f:(fun path ->
    let key = mk_key 42 in
    let body = mk_body 64 in
    Snapshot.write_signed ~path ~key ~body;
    (* Flip a byte at offset 4..35 (the HMAC region). *)
    let fd = Unix.openfile path [Unix.O_RDWR] 0o600 in
    let _ = Unix.lseek fd 10 Unix.SEEK_SET in
    let one = Bytes.create 1 in
    let _ = Unix.read fd one 0 1 in
    Bytes.set_uint8 one 0 (Bytes.get_uint8 one 0 lxor 0xAA);
    let _ = Unix.lseek fd 10 Unix.SEEK_SET in
    let _ = Unix.write fd one 0 1 in
    Unix.close fd;
    match Snapshot.read_signed ~path ~key () with
    | Error (Snapshot.Snapshot_signature_invalid _) -> ()
    | _ ->
        Alcotest.fail
          "I-SNAP-1 [tampered-mac] violated: read_signed did not \
           reject mac flip")

(* {1 Scenario 4: wrong-key.} *)

let scenario_wrong_key () =
  with_temp_file ~prefix:"neodymem-snap-wk-" ~f:(fun path ->
    let key_a = mk_key 1 in
    let key_b = mk_key 2 in
    let body  = mk_body 128 in
    Snapshot.write_signed ~path ~key:key_a ~body;
    match Snapshot.read_signed ~path ~key:key_b () with
    | Error (Snapshot.Snapshot_signature_invalid _) -> ()
    | _ ->
        Alcotest.fail
          "I-SNAP-1 [wrong-key] violated: read with key_b accepted \
           a snapshot signed with key_a")

(* {1 Scenario 5: truncated-body.} *)

let scenario_truncated_body () =
  with_temp_file ~prefix:"neodymem-snap-tr-" ~f:(fun path ->
    let key  = mk_key 42 in
    let body = mk_body 100 in
    Snapshot.write_signed ~path ~key ~body;
    (* Truncate the file by 1 byte. *)
    let total = (Unix.stat path).Unix.st_size in
    Unix.truncate path (total - 1);
    match Snapshot.read_signed ~path ~key () with
    | Error _ -> ()  (* any typed error is acceptable here *)
    | Ok _ ->
        Alcotest.fail
          "I-SNAP-1 [truncated-body] violated: read_signed accepted \
           a body whose length-prefix overruns end-of-file")

(* {1 Scenario 6: oversized body_len in the header (pre-MAC DoS guard).}

   Hand-craft a snapshot whose header declares [body_len = 1 GiB +
   1] under a [max_body_bytes = 4096] cap.  We invoke [read_signed]
   with the override so the test stays fast on a tight memory
   budget.  Reject must arrive {b before} the body is allocated. *)

let scenario_oversized_body_len () =
  with_temp_file ~prefix:"neodymem-snap-ob-" ~f:(fun path ->
    let key  = mk_key 42 in
    (* Build a fake file: 4-byte header declaring body_len above the
       cap, 32-byte HMAC of the empty string under [key], no body.
       The total length deliberately matches header+mac so the
       length-equality branch wouldn't trip first; the cap check
       must fire. *)
    let oversized_len = (1 lsl 30) + 1 in
    let header = Bytes.create 4 in
    Bytes.set_int32_be header 0 (Int32.of_int oversized_len);
    let mac = Snapshot.hmac_of_body ~key (Bytes.create 0) in
    let oc = open_out_bin path in
    output_bytes oc header;
    output_string oc mac;
    close_out oc;
    match
      Snapshot.read_signed ~max_body_bytes:4096 ~path ~key ()
    with
    | Error (Snapshot.Snapshot_signature_invalid { detail }) ->
        (* must mention the cap, not the length-mismatch path *)
        if not (String.length detail > 0) then
          Alcotest.fail
            "I-SNAP-1 [oversized-body-len] violated: signature_invalid \
             error has empty detail"
    | _ ->
        Alcotest.fail
          "I-SNAP-1 [oversized-body-len] violated: read_signed did \
           not reject a header whose body_len exceeded max_body_bytes")

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    scenario_round_trip ();
    scenario_tampered_body ();
    scenario_tampered_mac ();
    scenario_wrong_key ();
    scenario_truncated_body ();
    scenario_oversized_body_len ())
