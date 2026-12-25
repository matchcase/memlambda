#!/usr/bin/env python3
"""End-to-end verification of the memlambda memory layer.

This is a plain runnable script (NOT pytest): it uses asserts and prints,
and exits non-zero on any failure. It:

  1. Initializes a fresh neodymem substrate on a temp dir + temp socket and
     starts the prebuilt daemon.
  2. Exercises EVERY NeodymemClient method against the live daemon.
  3. Runs an extractor round-trip on a real sentence:
        extraction -> remember -> recall finds it -> why returns a justification.
  4. Kills the daemon, restarts it on the SAME dir, and asserts recall still
     finds the remembered memory (persistence across restart).

Run:  python3 agent/test_memory_layer.py
"""

import os
import signal
import subprocess
import sys
import tempfile
import time

# Make sibling modules importable when run as `python3 agent/test_memory_layer.py`.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import extractor
from neodymem_client import (
    NeodymemClient,
    NeodymemError,
    NeodymemTransportError,
    REAL_CONTEXT_ID,
)

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.path.join(REPO_ROOT, "_build", "default", "neodymem", "bin", "neodymem.exe")

# The real sentence from the task spec for the extractor round-trip.
ROUND_TRIP_SENTENCE = (
    "The staging database is read-only since June; "
    "Alice owns the deploy pipeline"
)


def log(msg):
    print(msg, flush=True)


def init_substrate(sub_dir):
    """neodymem init requires a NON-existent path (it creates the dir)."""
    proc = subprocess.run([BIN, "init", sub_dir],
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if proc.returncode != 0:
        raise RuntimeError("init failed (rc=%d): %s"
                           % (proc.returncode, proc.stdout.decode("utf-8", "replace")))


def start_daemon(sub_dir, sock_path, log_path):
    """Start the daemon and wait for the socket to appear. Returns Popen."""
    logf = open(log_path, "ab")
    proc = subprocess.Popen([BIN, "daemon", "--dir", sub_dir, "--socket", sock_path],
                            stdout=logf, stderr=subprocess.STDOUT)
    deadline = time.time() + 15.0
    while time.time() < deadline:
        if proc.poll() is not None:
            raise RuntimeError("daemon exited early (rc=%s); see %s"
                               % (proc.returncode, log_path))
        if os.path.exists(sock_path):
            # Socket file exists; give the listener a beat to accept.
            try:
                c = NeodymemClient(sock_path)
                c.close()
                return proc
            except NeodymemTransportError:
                pass
        time.sleep(0.1)
    raise RuntimeError("daemon socket %s never became ready" % sock_path)


def stop_daemon(proc):
    if proc is None:
        return
    if proc.poll() is None:
        proc.send_signal(signal.SIGTERM)
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=5)


def exercise_all_methods(client):
    """Call every NeodymemClient method and assert on its shape. Returns a
    dict of artifacts (memory ids etc.) for later phases."""
    log("\n=== Exercising every NeodymemClient method ===")

    # Handshake state populated by the constructor.
    assert client.agreed_version == 1, client.agreed_version
    assert client.namespace_prefix == "neodymem.v1.", client.namespace_prefix
    log("handshake: agreed_version=%s prefix=%s"
        % (client.agreed_version, client.namespace_prefix))

    # remember_proposition (binary relation, used later for conflicts/expand)
    prop = {"kind": "holds",
            "fluent": {"predicate": "lightOn",
                       "args": [{"kind": "id", "value": "kitchen"}]}}
    r = client.remember_proposition(prop, confidence=0.9,
                                    utterance="the kitchen light is on")
    mid = r["memory_id"]
    assert isinstance(mid, str) and mid, r
    log("remember_proposition: memory_id=%s" % mid)

    # recall
    hits = client.recall("kitchen light", k=5)
    assert isinstance(hits, list), hits
    assert any(h["memory_id"] == mid for h in hits), hits
    log("recall: %d hit(s), found our memory_id=%s" % (len(hits), mid))

    # why
    why = client.why(mid, caller_ctx_kind="Real")
    assert "root" in why and "table" in why, why
    assert why["root"]["kind"] in ("assumption", "redacted_hypo"), why["root"]
    log("why: root.kind=%s table_len=%d" % (why["root"]["kind"], len(why["table"])))

    # holds_now (hit + miss)
    pat = {"predicate": "lightOn", "args": [{"kind": "id", "value": "kitchen"}]}
    hn = client.holds_now(pat)
    assert hn["value"] == {"kind": "bool", "value": True}, hn
    miss = client.holds_now({"predicate": "noSuchFluent", "args": []})
    assert miss["value"] is None, miss
    log("holds_now: hit=%s miss=%s" % (hn["value"], miss["value"]))

    # valid_range
    vr = client.valid_range(pat)
    assert isinstance(vr, list) and vr, vr
    assert "lo" in vr[0] and "hi" in vr[0], vr
    log("valid_range: %d interval(s)" % len(vr))

    # assume -> holds_in -> would_conflict_on_commit -> diff -> commit
    assume_prop = {"kind": "holds",
                   "fluent": {"predicate": "doorOpen",
                              "args": [{"kind": "id", "value": "front"}]}}
    a = client.assume(assume_prop, confidence=1.0)
    cid = a["context_id"]
    assert a["kind"] == "Hypothetical", a
    assert cid.startswith("C"), cid
    log("assume: context_id=%s kind=%s" % (cid, a["kind"]))

    hi = client.holds_in(cid, {"predicate": "doorOpen",
                               "args": [{"kind": "id", "value": "front"}]})
    assert "value" in hi, hi
    log("holds_in: value=%s" % hi["value"])

    wc = client.would_conflict_on_commit(cid)
    assert isinstance(wc, list), wc
    log("would_conflict_on_commit: %d conflict(s)" % len(wc))

    d = client.diff(REAL_CONTEXT_ID, cid)
    assert d["ctx_a"] == REAL_CONTEXT_ID and d["ctx_b"] == cid, d
    assert isinstance(d["added_in_b"], list), d
    log("diff: added_in_b=%s removed_in_b=%s" % (d["added_in_b"], d["removed_in_b"]))

    cm = client.commit(cid, on_conflict="retract")
    assert cm["ctx"] == cid, cm
    assert cm["outcome"]["kind"] == "promoted", cm
    log("commit: outcome=%s promoted=%s"
        % (cm["outcome"]["kind"], cm["outcome"]["promoted_assumptions"]))

    # commit_with_recheck on a fresh hypothetical (clean -> promote)
    a2 = client.assume({"kind": "holds",
                        "fluent": {"predicate": "windowOpen",
                                   "args": [{"kind": "id", "value": "rear"}]}})
    cwr = client.commit_with_recheck(a2["context_id"], on_conflict="fail",
                                     conflicts_observed=[])
    assert cwr["ctx"] == a2["context_id"], cwr
    log("commit_with_recheck: outcome=%s" % cwr["outcome"]["kind"])

    # expand (empty seeds -> empty result, exercises the call)
    ex = client.expand(seeds=[], budget=16)
    assert isinstance(ex, list), ex
    log("expand: %d result(s)" % len(ex))

    # conflicts_with / expand_conflicts
    cw = client.conflicts_with(mid)
    assert "conflicts" in cw, cw
    ec = client.expand_conflicts([mid], budget=8)
    assert "conflicts" in ec, ec
    log("conflicts_with: %d  expand_conflicts: %d"
        % (len(cw["conflicts"]), len(ec["conflicts"])))

    # episodes: begin -> visible in list_episodes -> end -> gone
    ep = client.begin_episode("verification-episode")
    eid = ep["episode_id"]
    assert isinstance(eid, str) and eid, ep
    open_eps = client.list_episodes()
    open_ids = [e["episode_id"] for e in open_eps]
    assert eid in open_ids, (eid, open_eps)
    mine = [e for e in open_eps if e["episode_id"] == eid][0]
    assert mine["name"] == "verification-episode", mine
    assert "ns" in mine["started"], mine
    ee = client.end_episode(eid, outcome_kind="Success", reason="done")
    assert ee == {}, ee
    assert eid not in [e["episode_id"] for e in client.list_episodes()]
    log("begin_episode/list_episodes/end_episode: episode_id=%s closed" % eid)

    # Leave one episode OPEN so the persistence phase can assert the
    # daemon rediscovers interrupted work after a restart (crash resume).
    orphan = client.begin_episode("orphan-episode-for-restart")
    log("begin_episode: orphan %s left open for the restart phase"
        % orphan["episode_id"])

    # retract + forget on a throwaway memory
    r3 = client.remember_proposition(
        {"kind": "holds",
         "fluent": {"predicate": "temp",
                    "args": [{"kind": "id", "value": "throwaway"}]}})
    tmid = r3["memory_id"]
    assert client.retract(tmid, reason="verification cleanup") == {}, "retract"
    # forget is idempotent: forgetting the now-retracted id is still Ok
    assert client.forget(tmid) == {}, "forget"
    log("retract + forget: ok (memory_id=%s)" % tmid)

    # generic escape hatch
    raw_hits = client.call("recall", {"query": "kitchen light", "k": 3})
    assert isinstance(raw_hits, list), raw_hits
    log("call() escape hatch: recall returned %d hit(s)" % len(raw_hits))

    # error paths: NeodymemError on unknown memory id, unknown skill
    try:
        client.why("06FBZZZZZZZZZZZZZZZZZZZZZZ")
        raise AssertionError("expected NeodymemError for unknown memory_id")
    except NeodymemError as e:
        assert e.message == "unknown_memory_id", e.message
        log("error path: why(unknown) -> NeodymemError(%s, code=%s)"
            % (e.message, e.code))
    try:
        client.invoke_skill("nope", [])
        raise AssertionError("expected NeodymemError for unknown skill")
    except NeodymemError as e:
        assert e.message == "unknown_skill_id", e.message
        log("error path: invoke_skill(unknown) -> NeodymemError(%s, code=%s)"
            % (e.message, e.code))

    log("=== All NeodymemClient methods exercised OK ===")
    return {"kitchen_mid": mid, "orphan_eid": orphan["episode_id"]}


def exercise_extractor(client):
    """Extraction -> remember -> recall -> why round-trip on a real sentence."""
    log("\n=== Extractor round-trip ===")
    log("sentence: %r" % ROUND_TRIP_SENTENCE)

    props = extractor.extract_propositions(ROUND_TRIP_SENTENCE)
    assert isinstance(props, list) and props, "extractor returned no propositions"
    log("extract_propositions: %d proposition(s)" % len(props))
    for p in props:
        preds = p["fluent"]["predicate"]
        args = [a.get("value") for a in p["fluent"]["args"]]
        log("  - %s %s(%s)  utterance=%r"
            % (p["kind"], preds, ", ".join(map(str, args)), p.get("utterance")))

    records = extractor.remember_text(client, ROUND_TRIP_SENTENCE,
                                      provenance="ops-note")
    assert records, "remember_text committed nothing"
    committed_ids = {rec["memory_id"] for rec in records}
    log("remember_text: committed %d memory id(s)" % len(records))

    # recall should surface at least one of the committed memories.
    hits = client.recall("staging database read only", k=10)
    hit_ids = {h["memory_id"] for h in hits}
    assert committed_ids & hit_ids, (
        "recall did not surface any committed memory; committed=%s hits=%s"
        % (committed_ids, hit_ids))
    found = committed_ids & hit_ids
    log("recall('staging database read only'): found %d/%d committed memories"
        % (len(found), len(records)))

    # why on one of the found memories returns a justification.
    target = sorted(found)[0]
    why = client.why(target)
    assert "root" in why and why["root"].get("kind"), why
    log("why(%s): root.kind=%s" % (target, why["root"]["kind"]))

    log("=== Extractor round-trip OK ===")
    # Return one committed memory + its query for the persistence check.
    return {"committed_ids": committed_ids,
            "recall_query": "staging database read only"}


def exercise_persistence(sub_dir, sock_path, log_path, committed_ids, query,
                         orphan_eid):
    """Restart the daemon on the same dir and assert recall still finds it,
    and that the episode left open before the restart is rediscovered."""
    log("\n=== Persistence across restart ===")
    proc = start_daemon(sub_dir, sock_path, log_path)
    try:
        with NeodymemClient(sock_path) as client:
            # Crash-resume discovery: the open episode survives the restart
            # (rehydrated from the log), and closing it works post-replay.
            open_ids = [e["episode_id"] for e in client.list_episodes()]
            assert orphan_eid in open_ids, (
                "restart lost the open episode %s; open=%s"
                % (orphan_eid, open_ids))
            client.end_episode(orphan_eid, outcome_kind="Aborted",
                               reason="closed by restart phase")
            assert orphan_eid not in [e["episode_id"]
                                      for e in client.list_episodes()]
            log("after restart: open episode %s rediscovered and closed"
                % orphan_eid)

            hits = client.recall(query, k=10)
            hit_ids = {h["memory_id"] for h in hits}
            survivors = committed_ids & hit_ids
            assert survivors, (
                "after restart, recall(%r) lost the memory; committed=%s hits=%s"
                % (query, committed_ids, hit_ids))
            log("after restart: recall(%r) still finds %d/%d committed memories"
                % (query, len(survivors), len(committed_ids)))
            # And why still resolves a survivor.
            target = sorted(survivors)[0]
            why = client.why(target)
            assert "root" in why, why
            log("after restart: why(%s) root.kind=%s"
                % (target, why["root"]["kind"]))
    finally:
        stop_daemon(proc)
    log("=== Persistence OK ===")


def main():
    if not os.path.exists(BIN):
        log("FATAL: daemon binary not found at %s" % BIN)
        return 1

    work = tempfile.mkdtemp(prefix="memlambda-test-")
    sub_dir = os.path.join(work, "substrate")  # init creates this; must not pre-exist
    sock_path = os.path.join(work, "nd.sock")
    log_path = os.path.join(work, "daemon.log")
    log("workdir: %s" % work)

    proc = None
    try:
        init_substrate(sub_dir)
        log("init: substrate at %s" % sub_dir)
        proc = start_daemon(sub_dir, sock_path, log_path)
        log("daemon: started (pid=%s) on %s" % (proc.pid, sock_path))

        with NeodymemClient(sock_path) as client:
            method_artifacts = exercise_all_methods(client)
            artifacts = exercise_extractor(client)

        # Stop the daemon, then restart on the same dir for persistence.
        stop_daemon(proc)
        proc = None
        log("daemon: stopped for persistence test")

        exercise_persistence(sub_dir, sock_path, log_path,
                             artifacts["committed_ids"], artifacts["recall_query"],
                             method_artifacts["orphan_eid"])

        log("\nALL CHECKS PASSED")
        return 0
    except Exception as e:  # noqa: BLE001 - top-level test reporter
        import traceback
        log("\nFAILURE: %s" % e)
        traceback.print_exc()
        if os.path.exists(log_path):
            log("\n--- daemon.log tail ---")
            with open(log_path, "r", errors="replace") as f:
                log("".join(f.readlines()[-20:]))
        return 1
    finally:
        stop_daemon(proc)


if __name__ == "__main__":
    sys.exit(main())
