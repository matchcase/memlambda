(* §19.5 reproducibility: capture host + toolchain fingerprint
   alongside every bench run so re-runs across hosts/builds are
   trivially comparable.  Dumped under the [fingerprint] key of
   the result JSON.

   Fields:
     git_sha       - short HEAD SHA from [git rev-parse], or
                     "unknown" outside a git tree.
     hostname      - [Unix.gethostname] result.
     cpu_model     - first [model name] line of /proc/cpuinfo,
                     or "unknown" off-Linux.
     os_type       - [Sys.os_type].
     word_size     - [Sys.word_size].
     ocaml_version; [Sys.ocaml_version]. *)

type t = {
  git_sha       : string;
  hostname      : string;
  cpu_model     : string;
  os_type       : string;
  word_size     : int;
  ocaml_version : string;
}

let read_lines (path : string) : string list =
  try
    let ic = open_in path in
    let rec loop acc =
      match try Some (input_line ic) with End_of_file -> None with
      | None -> List.rev acc
      | Some line -> loop (line :: acc)
    in
    let lines = loop [] in
    close_in ic;
    lines
  with _ -> []

let starts_with (s : string) (p : string) : bool =
  String.length s >= String.length p
  && String.sub s 0 (String.length p) = p

let detect_cpu_model () : string =
  let lines = read_lines "/proc/cpuinfo" in
  match List.find_opt (fun l -> starts_with l "model name") lines with
  | None -> "unknown"
  | Some l ->
      (match String.index_opt l ':' with
       | None -> "unknown"
       | Some i ->
           String.trim
             (String.sub l (i + 1) (String.length l - i - 1)))

let detect_git_sha () : string =
  let cmd = "git rev-parse --short=12 HEAD 2>/dev/null" in
  try
    let ic = Unix.open_process_in cmd in
    let line = try input_line ic with End_of_file -> "" in
    let _ = Unix.close_process_in ic in
    if line = "" then "unknown" else line
  with _ -> "unknown"

let collect () : t = {
  git_sha       = detect_git_sha ();
  hostname      = (try Unix.gethostname () with _ -> "unknown");
  cpu_model     = detect_cpu_model ();
  os_type       = Sys.os_type;
  word_size     = Sys.word_size;
  ocaml_version = Sys.ocaml_version;
}

let to_json (t : t) : Yojson.Basic.t =
  `Assoc [
    "git_sha",       `String t.git_sha;
    "hostname",      `String t.hostname;
    "cpu_model",     `String t.cpu_model;
    "os_type",       `String t.os_type;
    "word_size",     `Int t.word_size;
    "ocaml_version", `String t.ocaml_version;
  ]
