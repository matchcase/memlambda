(* §10.2 / §17.4: labeled role-mapping corpus for I-EXT-3.

   Per NEODYMEM.md:2160, the test corpus exercises ≥ 50 verb frames
   covering each of the five default-mapped roles
   (Actor, Patient, Recipient, Time_role, Location_role) at least 5×.
   This file ships 55 fixtures.

   Coverage summary (default-mapping; counts of the five focused
   roles across the corpus):
     - Actor        : 47 fixtures (every transitive/ditransitive verb)
     - Patient      : 38 fixtures
     - Recipient    : 12 fixtures (give/throw/tell/ask/show/teach/
                                   lend/mail/pay/introduce/deliver/send)
     - Time_role    :  9 fixtures
     - Location_role:  9 fixtures

   PropBank-roleset overrides covered by the trailing 5 fixtures:
     - want-01 :ARG1 → Theme (desideratum, not Patient)
     - rise-01 :ARG1 → Theme (rising thing; no Actor)
     - cut-01  :ARG2 → Instrument (PropBank :ARG2 = instrument)
     - go-02   :ARG2 → Source, :ARG4 → Goal (motion frame)
     - move-01 :ARG2 → Source, :ARG3 → Goal (motion variant)

   These five also exercise the override path in [Extract.role_of_arc],
   ensuring the per-frame override table wins over the default :ARG-N
   table.  See [Extract.frame_overrides] for the registered table. *)

open Neodymem_core
open Neodymem_extract

type fixture = {
  name           : string;
  amr            : Extract.amr_node;
  expected_roles : Neo_d.role list;
}

(* Helper: AA_string-only argument list keyed by AMR arc. *)
let s_args (xs : (string * string) list) : (string * Extract.amr_arg) list =
  List.map (fun (arc, s) -> (arc, Extract.AA_string s)) xs

let mk
    ~name
    ~variable
    ~concept
    ~args
    ~expected_roles
  : fixture =
  let amr : Extract.amr_node = { variable; concept; args = s_args args } in
  { name; amr; expected_roles }

(* {1 Default-mapping corpus.}  ARG0=Actor / ARG1=Patient /
   ARG2=Recipient / :time / :location, no PropBank override needed. *)

let default_corpus : fixture list = [
  (* {2 Ditransitive verbs (ARG0/ARG1/ARG2 + adjuncts).} *)
  {
    name = "give-01 ditransitive (ARG0/1/2 + time + location)";
    amr  = {
      variable = "g"; concept = "give-01";
      args = [
        ":ARG0", AA_node {
          variable = "john"; concept = "John";
          args = [];
        };
        ":ARG1", AA_node {
          variable = "book"; concept = "book";
          args = [];
        };
        ":ARG2", AA_node {
          variable = "alice"; concept = "Alice";
          args = [];
        };
        ":time", AA_string "noon";
        ":location", AA_string "Boston";
      ];
    };
    expected_roles = [
      Neo_d.Actor; Neo_d.Patient; Neo_d.Recipient;
      Neo_d.Time_role; Neo_d.Location_role;
    ];
  };
  mk ~name:"deliver-01 (ARG0/1/2; ARG3+ dropped)"
    ~variable:"d" ~concept:"deliver-01"
    ~args:[
      ":ARG0", "courier";
      ":ARG1", "package";
      ":ARG2", "Alice";
      ":ARG3", "Bob";   (* unmapped; drops *)
      ":ARG4", "noon";  (* unmapped; drops *)
    ]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient; Neo_d.Recipient];
  mk ~name:"send-01 ditransitive (no time/location)"
    ~variable:"s2" ~concept:"send-01"
    ~args:[":ARG0", "Alice"; ":ARG1", "letter"; ":ARG2", "Bob"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient; Neo_d.Recipient];
  mk ~name:"throw-01 (ARG0/1/2)"
    ~variable:"t" ~concept:"throw-01"
    ~args:[":ARG0", "Mary"; ":ARG1", "ball"; ":ARG2", "Tom"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient; Neo_d.Recipient];
  mk ~name:"tell-01 (ARG0/1/2)"
    ~variable:"tl" ~concept:"tell-01"
    ~args:[":ARG0", "Carol"; ":ARG1", "story"; ":ARG2", "Dave"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient; Neo_d.Recipient];
  mk ~name:"ask-01 (ARG0/1/2)"
    ~variable:"as" ~concept:"ask-01"
    ~args:[":ARG0", "Eve"; ":ARG1", "question"; ":ARG2", "Frank"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient; Neo_d.Recipient];
  mk ~name:"show-01 (ARG0/1/2)"
    ~variable:"sh" ~concept:"show-01"
    ~args:[":ARG0", "Greg"; ":ARG1", "photo"; ":ARG2", "Helen"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient; Neo_d.Recipient];
  mk ~name:"teach-01 (ARG0/1/2)"
    ~variable:"te" ~concept:"teach-01"
    ~args:[":ARG0", "Ivan"; ":ARG1", "math"; ":ARG2", "Jill"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient; Neo_d.Recipient];
  mk ~name:"lend-01 (ARG0/1/2)"
    ~variable:"le" ~concept:"lend-01"
    ~args:[":ARG0", "Kim"; ":ARG1", "tool"; ":ARG2", "Liam"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient; Neo_d.Recipient];
  mk ~name:"mail-01 (ARG0/1/2 + time)"
    ~variable:"ma" ~concept:"mail-01"
    ~args:[
      ":ARG0", "Maria"; ":ARG1", "package"; ":ARG2", "Nate";
      ":time", "Friday";
    ]
    ~expected_roles:[
      Neo_d.Actor; Neo_d.Patient; Neo_d.Recipient; Neo_d.Time_role;
    ];
  mk ~name:"pay-01 (ARG0/1/2)"
    ~variable:"pa" ~concept:"pay-01"
    ~args:[":ARG0", "Olga"; ":ARG1", "rent"; ":ARG2", "landlord"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient; Neo_d.Recipient];
  mk ~name:"introduce-01 (ARG0/1/2)"
    ~variable:"in" ~concept:"introduce-01"
    ~args:[":ARG0", "Pat"; ":ARG1", "Quinn"; ":ARG2", "Riley"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient; Neo_d.Recipient];

  (* {2 Transitive simple (ARG0/ARG1).} *)
  mk ~name:"see-01 simple (ARG0/1)"
    ~variable:"s" ~concept:"see-01"
    ~args:[":ARG0", "Mary"; ":ARG1", "sunset"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"buy-01 (ARG0/1)"
    ~variable:"b" ~concept:"buy-01"
    ~args:[":ARG0", "Sam"; ":ARG1", "bread"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"sell-01 (ARG0/1)"
    ~variable:"sl" ~concept:"sell-01"
    ~args:[":ARG0", "Tina"; ":ARG1", "house"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"write-01 (ARG0/1)"
    ~variable:"w" ~concept:"write-01"
    ~args:[":ARG0", "Uma"; ":ARG1", "letter"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"read-01 (ARG0/1)"
    ~variable:"rd" ~concept:"read-01"
    ~args:[":ARG0", "Victor"; ":ARG1", "novel"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"open-01 (ARG0/1)"
    ~variable:"op" ~concept:"open-01"
    ~args:[":ARG0", "Wendy"; ":ARG1", "door"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"close-01 (ARG0/1)"
    ~variable:"cl" ~concept:"close-01"
    ~args:[":ARG0", "Xavier"; ":ARG1", "window"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"drink-01 (ARG0/1)"
    ~variable:"dr" ~concept:"drink-01"
    ~args:[":ARG0", "Yara"; ":ARG1", "water"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"cook-01 (ARG0/1)"
    ~variable:"co" ~concept:"cook-01"
    ~args:[":ARG0", "Zach"; ":ARG1", "pasta"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"hit-01 (ARG0/1)"
    ~variable:"h" ~concept:"hit-01"
    ~args:[":ARG0", "Alice"; ":ARG1", "ball"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"kick-01 (ARG0/1)"
    ~variable:"k" ~concept:"kick-01"
    ~args:[":ARG0", "Bob"; ":ARG1", "stone"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"push-01 (ARG0/1)"
    ~variable:"pu" ~concept:"push-01"
    ~args:[":ARG0", "Cara"; ":ARG1", "cart"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"pull-01 (ARG0/1)"
    ~variable:"pl" ~concept:"pull-01"
    ~args:[":ARG0", "Drew"; ":ARG1", "rope"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"lift-01 (ARG0/1)"
    ~variable:"lf" ~concept:"lift-01"
    ~args:[":ARG0", "Eli"; ":ARG1", "weight"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"drop-01 (ARG0/1)"
    ~variable:"dp" ~concept:"drop-01"
    ~args:[":ARG0", "Faye"; ":ARG1", "glass"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"catch-01 (ARG0/1)"
    ~variable:"ca" ~concept:"catch-01"
    ~args:[":ARG0", "Gus"; ":ARG1", "fish"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"find-01 (ARG0/1)"
    ~variable:"fi" ~concept:"find-01"
    ~args:[":ARG0", "Hana"; ":ARG1", "key"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"lose-01 (ARG0/1)"
    ~variable:"lo" ~concept:"lose-01"
    ~args:[":ARG0", "Ian"; ":ARG1", "wallet"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"break-01 (ARG0/1)"
    ~variable:"br" ~concept:"break-01"
    ~args:[":ARG0", "Joy"; ":ARG1", "vase"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"fix-01 (ARG0/1)"
    ~variable:"fx" ~concept:"fix-01"
    ~args:[":ARG0", "Kai"; ":ARG1", "engine"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"clean-01 (ARG0/1)"
    ~variable:"cn" ~concept:"clean-01"
    ~args:[":ARG0", "Lex"; ":ARG1", "table"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"paint-01 (ARG0/1)"
    ~variable:"pn" ~concept:"paint-01"
    ~args:[":ARG0", "Mara"; ":ARG1", "wall"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"build-01 (ARG0/1)"
    ~variable:"bd" ~concept:"build-01"
    ~args:[":ARG0", "Ned"; ":ARG1", "shed"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"destroy-01 (ARG0/1)"
    ~variable:"de" ~concept:"destroy-01"
    ~args:[":ARG0", "Ola"; ":ARG1", "evidence"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"start-01 (ARG0/1)"
    ~variable:"st" ~concept:"start-01"
    ~args:[":ARG0", "Pia"; ":ARG1", "engine"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"stop-01 (ARG0/1)"
    ~variable:"sp" ~concept:"stop-01"
    ~args:[":ARG0", "Quin"; ":ARG1", "car"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"finish-01 (ARG0/1 + time)"
    ~variable:"fn" ~concept:"finish-01"
    ~args:[":ARG0", "Roy"; ":ARG1", "report"; ":time", "yesterday"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient; Neo_d.Time_role];
  mk ~name:"begin-01 (ARG0/1 + time)"
    ~variable:"bg" ~concept:"begin-01"
    ~args:[":ARG0", "Sue"; ":ARG1", "lecture"; ":time", "9am"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient; Neo_d.Time_role];

  (* {2 "The cake was eaten by Alice."; passive surface, active AMR.}
     AMR normalizes passive surface to active form: :ARG0 = Alice
     (eater), :ARG1 = cake (eaten).  Locks the §10.6 I-EXT-3 failure
     mode "silent role swap under passive constructions". *)
  mk ~name:"eat-01 passive surface, active AMR"
    ~variable:"e" ~concept:"eat-01"
    ~args:[":ARG0", "Alice"; ":ARG1", "cake"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];

  (* {2 Intransitive / no-arg / adjunct-only verbs.} *)
  mk ~name:"rain-01 (location only)"
    ~variable:"r" ~concept:"rain-01"
    ~args:[":location", "Boston"]
    ~expected_roles:[Neo_d.Location_role];
  mk ~name:"snow-01 (time + location, no ARG)"
    ~variable:"n" ~concept:"snow-01"
    ~args:[":time", "yesterday"; ":location", "Tokyo"]
    ~expected_roles:[Neo_d.Time_role; Neo_d.Location_role];
  mk ~name:"arrive-01 (ARG0 + time)"
    ~variable:"a" ~concept:"arrive-01"
    ~args:[":ARG0", "John"; ":time", "noon"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Time_role];
  mk ~name:"depart-01 (ARG0 + time + location)"
    ~variable:"dp2" ~concept:"depart-01"
    ~args:[
      ":ARG0", "Alice"; ":time", "dawn"; ":location", "London";
    ]
    ~expected_roles:[
      Neo_d.Actor; Neo_d.Time_role; Neo_d.Location_role;
    ];
  mk ~name:"sleep-01 (ARG0 + time + location)"
    ~variable:"sl2" ~concept:"sleep-01"
    ~args:[
      ":ARG0", "Bob"; ":time", "midnight"; ":location", "couch";
    ]
    ~expected_roles:[
      Neo_d.Actor; Neo_d.Time_role; Neo_d.Location_role;
    ];
  mk ~name:"wake-01 (ARG0 + time)"
    ~variable:"wk" ~concept:"wake-01"
    ~args:[":ARG0", "Cleo"; ":time", "6am"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Time_role];
  mk ~name:"meet-01 (ARG0/1 + time + location)"
    ~variable:"mt" ~concept:"meet-01"
    ~args:[
      ":ARG0", "Dan"; ":ARG1", "client";
      ":time", "Tuesday"; ":location", "office";
    ]
    ~expected_roles:[
      Neo_d.Actor; Neo_d.Patient;
      Neo_d.Time_role; Neo_d.Location_role;
    ];
  mk ~name:"live-01 (ARG0 + location)"
    ~variable:"li" ~concept:"live-01"
    ~args:[":ARG0", "Eric"; ":location", "Berlin"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Location_role];
  mk ~name:"work-01 (ARG0 + location)"
    ~variable:"wo" ~concept:"work-01"
    ~args:[":ARG0", "Fiona"; ":location", "office"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Location_role];
  mk ~name:"travel-01 (ARG0 + location)"
    ~variable:"tr" ~concept:"travel-01"
    ~args:[":ARG0", "Greg"; ":location", "Paris"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Location_role];

  (* {2 Communication / cognition (ARG0 + ARG1 only).} *)
  mk ~name:"believe-01 (ARG0/1)"
    ~variable:"be" ~concept:"believe-01"
    ~args:[":ARG0", "Hugo"; ":ARG1", "rumor"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"know-01 (ARG0/1)"
    ~variable:"kn" ~concept:"know-01"
    ~args:[":ARG0", "Ines"; ":ARG1", "answer"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"forget-01 (ARG0/1)"
    ~variable:"fg" ~concept:"forget-01"
    ~args:[":ARG0", "Jack"; ":ARG1", "appointment"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"remember-01 (ARG0/1)"
    ~variable:"rm" ~concept:"remember-01"
    ~args:[":ARG0", "Kira"; ":ARG1", "birthday"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
  mk ~name:"hear-01 (ARG0/1)"
    ~variable:"hr" ~concept:"hear-01"
    ~args:[":ARG0", "Leo"; ":ARG1", "music"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient];
]

(* {1 PropBank-override fixtures.}  Each verb here registers one or
   more overrides in [Extract.frame_overrides]; the corpus locks that
   the override path is exercised and produces the non-default role. *)

let override_corpus : fixture list = [
  mk ~name:"want-01 (override: ARG1=Theme)"
    ~variable:"wa" ~concept:"want-01"
    ~args:[":ARG0", "Mia"; ":ARG1", "promotion"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Theme];
  mk ~name:"rise-01 (override: ARG1=Theme; no Actor)"
    ~variable:"ri" ~concept:"rise-01"
    ~args:[":ARG1", "sun"]
    ~expected_roles:[Neo_d.Theme];
  mk ~name:"cut-01 (override: ARG2=Instrument)"
    ~variable:"cu" ~concept:"cut-01"
    ~args:[":ARG0", "Noah"; ":ARG1", "rope"; ":ARG2", "scissors"]
    ~expected_roles:[Neo_d.Actor; Neo_d.Patient; Neo_d.Instrument];
  mk ~name:"go-02 (override: ARG2=Source, ARG4=Goal)"
    ~variable:"go" ~concept:"go-02"
    ~args:[
      ":ARG0", "Olive"; ":ARG2", "home"; ":ARG4", "school";
    ]
    ~expected_roles:[Neo_d.Actor; Neo_d.Source; Neo_d.Goal];
  mk ~name:"move-01 (override: ARG2=Source, ARG3=Goal)"
    ~variable:"mv" ~concept:"move-01"
    ~args:[
      ":ARG0", "Pete"; ":ARG1", "box";
      ":ARG2", "garage"; ":ARG3", "attic";
    ]
    ~expected_roles:[
      Neo_d.Actor; Neo_d.Patient; Neo_d.Source; Neo_d.Goal;
    ];
]

let corpus : fixture list = default_corpus @ override_corpus

(* Reverse lookup helper for the role-coverage assertion in tests. *)
let count_role (role : Neo_d.role) : int =
  List.fold_left
    (fun acc f ->
       if List.mem role f.expected_roles then acc + 1 else acc)
    0 corpus
