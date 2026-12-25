(* Serialize publication with API reads, including nested host calls. Direct
   mutation of exposed subsystem handles is outside this API contract. *)
type t = {
  mutex : Mutex.t;
  changed : Condition.t;
  mutable owner : int option;
  mutable depth : int;
  (* Threads currently blocked waiting to acquire the gate.  Exposed so
     tests can establish that a reader actually reached the gate instead
     of relying on a sleep. *)
  mutable waiters : int;
}

let create () = {
  mutex = Mutex.create (); changed = Condition.create ();
  owner = None; depth = 0; waiters = 0;
}

let with_lock t f =
  let me = Thread.id (Thread.self ()) in
  Mutex.lock t.mutex;
  while t.owner <> None && t.owner <> Some me do
    t.waiters <- t.waiters + 1;
    Condition.wait t.changed t.mutex;
    t.waiters <- t.waiters - 1
  done;
  t.owner <- Some me;
  t.depth <- t.depth + 1;
  Mutex.unlock t.mutex;
  Fun.protect f ~finally:(fun () ->
    Mutex.lock t.mutex;
    t.depth <- t.depth - 1;
    if t.depth = 0 then begin
      t.owner <- None;
      Condition.broadcast t.changed
    end;
    Mutex.unlock t.mutex)

(* Snapshot of the number of threads waiting on the gate. *)
let waiters t =
  Mutex.lock t.mutex;
  let n = t.waiters in
  Mutex.unlock t.mutex;
  n
