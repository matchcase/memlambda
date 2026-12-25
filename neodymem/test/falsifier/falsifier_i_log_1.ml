(* I-LOG-1 falsifier (NEODYMEM.md:1353, §5.4).

   Adversarial probe: simulate the three crash patterns the spec
   pins under [Log.recover]:

     1. trailing-garbage: append N valid frames, then write a stray
        byte; on reopen+recover, the stray byte is truncated and
        replay surfaces exactly N payloads.

     2. partial-frame: append N valid frames, then write only the
        length-prefix of a frame whose payload never landed; recover
        truncates the partial frame; replay surfaces N payloads.

     3. crc-mismatch: write a frame whose payload bytes have been
        flipped after CRC computation; recover treats it as the
        corruption boundary and truncates from there forward.

   Per §5.4: "first record with a valid CRC defines the recovery
   point; everything past that point is silently truncated."  A
   regression in the recovery scan that, e.g., ignored the CRC or
   misread the length-prefix would re-emit corrupted payloads or
   crash on replay.

   Detection signal: replay raises, replay re-emits the wrong
   number of entries, or recover does not truncate the trailing
   bytes. *)

open Neodymem_core

module Log = Neodymem_store.Log

let with_temp_log ~(f : Log.t -> 'a) : 'a =
  let tmp = Filename.temp_file "neodymem-log-falsifier-" ".bin" in
  Sys.remove tmp;
  let log = Log.create ~path:tmp in
  let cleanup () =
    (try Log.close log with _ -> ());
    (try Sys.remove tmp with _ -> ())
  in
  match f log with
  | x -> cleanup (); x
  | exception e -> cleanup (); raise e

let with_reopen ~path ~(f : Log.t -> 'a) : 'a =
  let log = Log.open_existing ~path in
  match f log with
  | x -> Log.close log; x
  | exception e -> (try Log.close log with _ -> ()); raise e

let mk_payload (i : int) : Log.payload =
  Log.L_retract {
    aid = i;
    reason = Printf.sprintf "i-log-1 reason %d" i;
    at = Neodymem_core.Time.now ();
  }

let count_replayed (log : Log.t) : int =
  let n = ref 0 in
  Log.replay log (fun _ -> incr n);
  !n

(* {1 Scenario 1: trailing-garbage byte after valid frames.} *)

let scenario_trailing_garbage () =
  let path = Filename.temp_file "neodymem-log-i_log_1-" ".bin" in
  Sys.remove path;
  let log = Log.create ~path in
  for i = 1 to 5 do
    let _ = Log.append log (mk_payload i) in ()
  done;
  Log.close log;
  (* Append 1 stray byte. *)
  let fd = Unix.openfile path [Unix.O_WRONLY; Unix.O_APPEND] 0o600 in
  let _ = Unix.write_substring fd "X" 0 1 in
  Unix.close fd;
  with_reopen ~path ~f:(fun reopened ->
    let truncated = Log.recover reopened in
    if truncated <> 1 then
      Alcotest.failf
        "I-LOG-1 [trailing-garbage] violated: recover truncated %d \
         bytes; expected 1" truncated;
    let n = count_replayed reopened in
    if n <> 5 then
      Alcotest.failf
        "I-LOG-1 [trailing-garbage] violated: replay surfaced %d \
         entries; expected 5" n);
  Sys.remove path

(* {1 Scenario 2: partial-frame (length-prefix only).} *)

let scenario_partial_frame () =
  let path = Filename.temp_file "neodymem-log-i_log_1b-" ".bin" in
  Sys.remove path;
  let log = Log.create ~path in
  for i = 1 to 4 do
    let _ = Log.append log (mk_payload i) in ()
  done;
  Log.close log;
  (* Write an 8-byte "header" claiming a 1000-byte payload; the
     payload itself never landed. *)
  let fd = Unix.openfile path [Unix.O_WRONLY; Unix.O_APPEND] 0o600 in
  let header = Bytes.create 8 in
  Bytes.set_int32_be header 0 1000l;
  Bytes.set_int32_be header 4 0x12345678l;
  let _ = Unix.write fd header 0 8 in
  Unix.close fd;
  with_reopen ~path ~f:(fun reopened ->
    let truncated = Log.recover reopened in
    if truncated <> 8 then
      Alcotest.failf
        "I-LOG-1 [partial-frame] violated: recover truncated %d \
         bytes; expected 8 (the orphan header)" truncated;
    let n = count_replayed reopened in
    if n <> 4 then
      Alcotest.failf
        "I-LOG-1 [partial-frame] violated: replay surfaced %d \
         entries; expected 4" n);
  Sys.remove path

(* {1 Scenario 3: CRC-mismatch on the last frame.} *)

let scenario_crc_mismatch () =
  let path = Filename.temp_file "neodymem-log-i_log_1c-" ".bin" in
  Sys.remove path;
  let log = Log.create ~path in
  for i = 1 to 3 do
    let _ = Log.append log (mk_payload i) in ()
  done;
  let last_off = Log.append log (mk_payload 999) in
  Log.close log;
  (* Flip one byte of the last frame's payload; CRC stored in the
     frame header still reflects the original payload, so reread
     should fail CRC. *)
  let fd = Unix.openfile path [Unix.O_RDWR] 0o600 in
  let header_off = last_off in
  let payload_off = Int64.add header_off 8L in
  let _ = Unix.LargeFile.lseek fd payload_off Unix.SEEK_SET in
  let one = Bytes.create 1 in
  let _ = Unix.read fd one 0 1 in
  Bytes.set_uint8 one 0 (Bytes.get_uint8 one 0 lxor 0xFF);
  let _ = Unix.LargeFile.lseek fd payload_off Unix.SEEK_SET in
  let _ = Unix.write fd one 0 1 in
  Unix.close fd;
  with_reopen ~path ~f:(fun reopened ->
    let _ = Log.recover reopened in
    let n = count_replayed reopened in
    if n <> 3 then
      Alcotest.failf
        "I-LOG-1 [crc-mismatch] violated: replay surfaced %d \
         entries; expected 3 (corrupted frame must be truncated)" n);
  Sys.remove path

(* {1 Scenario 4: round-trip; clean log replays N for N appends.} *)

let scenario_round_trip () =
  with_temp_log ~f:(fun log ->
    let n_in = 10 in
    for i = 1 to n_in do
      let _ = Log.append log (mk_payload i) in ()
    done;
    let n_out = count_replayed log in
    if n_out <> n_in then
      Alcotest.failf
        "I-LOG-1 [round-trip] violated: appended %d, replay surfaced \
         %d" n_in n_out)

(* {1 Scenario 5: append offsets walk strictly monotonically.}

   I-LOG-1's framing is byte-addressed: every [append] returns the
   start offset of its frame, so [offsets] across N appends must be
   strictly increasing.  A regression that, e.g., recomputed [t.size]
   by re-stat-ing the file would surface a non-monotone sequence
   here.  (Folded in from the abandoned I-STORE-1 falsifier whose
   higher-level coupling claim isn't yet testable on the substrate.) *)

let scenario_offsets_monotone () =
  with_temp_log ~f:(fun log ->
    let n = 50 in
    let offsets = Array.make n 0L in
    for i = 0 to n - 1 do
      offsets.(i) <- Log.append log (mk_payload i)
    done;
    for i = 1 to n - 1 do
      if Int64.compare offsets.(i - 1) offsets.(i) >= 0 then
        Alcotest.failf
          "I-LOG-1 [offsets-monotone] violated at i=%d: prev=%Ld \
           curr=%Ld" i offsets.(i - 1) offsets.(i)
    done)

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    scenario_round_trip ();
    scenario_offsets_monotone ();
    scenario_trailing_garbage ();
    scenario_partial_frame ();
    scenario_crc_mismatch ())
