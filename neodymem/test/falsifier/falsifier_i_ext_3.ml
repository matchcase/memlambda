(* I-EXT-3 falsifier (NEODYMEM.md:2160, §10.6).

   Adversarial probe: drive [Extract.role_of_arc] across the
   default-table arcs and a sample of PropBank-frame overrides;
   assert the per-frame override wins where defined and the default
   table applies elsewhere.

   The full corpus-driven test (≥50 verb frames × ≥5 instances each)
   lives in the §10.6 unit suite; this falsifier targets the
   small handful of canonical divergences from the default
   :ARG-N table the spec calls out.

   Cases:
     - Default :ARG0  → Actor
     - Default :ARG1  → Patient
     - Default :ARG2  → Recipient
     - Default :time  → Time_role
     - Default :location → Location_role
     - want-01 :ARG1  → Theme   (override; default would be Patient)
     - cut-01  :ARG2  → Instrument (override; default Recipient)
     - go-02   :ARG2  → Source  (override; default Recipient)
     - rise-01 :ARG1  → Theme   (override; intransitive)
     - Unknown arc :foo → None  (no default mapping)

   Detection signal: any case maps to the wrong role. *)

open Neodymem_core
open Neodymem_extract

let role_eq (a : Neo_d.role) (b : Neo_d.role) : bool = a = b

let role_str (r : Neo_d.role) : string =
  match r with
  | Neo_d.Actor -> "Actor"
  | Neo_d.Patient -> "Patient"
  | Neo_d.Recipient -> "Recipient"
  | Neo_d.Theme -> "Theme"
  | Neo_d.Source -> "Source"
  | Neo_d.Goal -> "Goal"
  | Neo_d.Instrument -> "Instrument"
  | Neo_d.Time_role -> "Time_role"
  | Neo_d.Location_role -> "Location_role"
  | _ -> "<other>"

let probe ~frame ~arc ~expected =
  match Extract.role_of_arc ~frame_concept:frame arc with
  | Some r when role_eq r expected -> ()
  | Some other ->
      Alcotest.failf
        "I-EXT-3 violated: %s/%s mapped to %s, expected %s"
        frame arc (role_str other) (role_str expected)
  | None ->
      Alcotest.failf
        "I-EXT-3 violated: %s/%s unmapped, expected %s"
        frame arc (role_str expected)

let probe_unmapped ~frame ~arc =
  match Extract.role_of_arc ~frame_concept:frame arc with
  | None -> ()
  | Some r ->
      Alcotest.failf
        "I-EXT-3 violated: %s/%s mapped to %s, expected None"
        frame arc (role_str r)

let run () : [`Detected | `Missed] =
  Falsifier_runner.run_one (fun () ->
    (* Default table on a frame with no overrides. *)
    probe ~frame:"unknown-frame" ~arc:":ARG0" ~expected:Neo_d.Actor;
    probe ~frame:"unknown-frame" ~arc:":ARG1" ~expected:Neo_d.Patient;
    probe ~frame:"unknown-frame" ~arc:":ARG2" ~expected:Neo_d.Recipient;
    probe ~frame:"unknown-frame" ~arc:":time" ~expected:Neo_d.Time_role;
    probe ~frame:"unknown-frame" ~arc:":location" ~expected:Neo_d.Location_role;

    (* Per-frame overrides win over default. *)
    probe ~frame:"want-01" ~arc:":ARG1" ~expected:Neo_d.Theme;
    probe ~frame:"want-01" ~arc:":ARG0" ~expected:Neo_d.Actor;
    probe ~frame:"cut-01"  ~arc:":ARG2" ~expected:Neo_d.Instrument;
    probe ~frame:"go-02"   ~arc:":ARG2" ~expected:Neo_d.Source;
    probe ~frame:"go-02"   ~arc:":ARG4" ~expected:Neo_d.Goal;
    probe ~frame:"rise-01" ~arc:":ARG1" ~expected:Neo_d.Theme;
    probe ~frame:"move-01" ~arc:":ARG3" ~expected:Neo_d.Goal;

    (* Unknown arc must produce None. *)
    probe_unmapped ~frame:"unknown-frame" ~arc:":foo";
    probe_unmapped ~frame:"want-01" ~arc:":ARG7")
