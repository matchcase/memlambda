#!/usr/bin/env python3
"""Showpiece: λ-RTool real tool execution against a live SQLite database.

The scenario: a tool-calling agent must look up orders by customer name, where
the name is hostile user input ("little Bobby Tables"):

    Robert'); DROP TABLE orders;--

Two programs, one database:

  (a) THE WELL-TYPED PROGRAM (cribbed from lambda-rtool/skill.md §9). User input
      is read as String<raw>, run through a Pure quoting routine that produces a
      SQL[Fragment(Literal)], spliced into a host-supplied template via template_sql to
      mint the only thing run_query accepts; String<sink=SQL[Final]>. The host's
      run_query tool executes that taint-checked string against a REAL in-memory
      sqlite3 `orders` table with cursor.execute() (single statement only). The
      injection is neutralised: the hostile name is confined to a quoted literal,
      it matches no customer, the DROP TABLE never fires, and the table survives.

  (b) THE NAIVE PROGRAM. It passes the raw user input straight into the
      run_query sink. This never runs: the typechecker rejects it statically with
      its verbatim "String<raw> is not a subtype of String<sink=SQL[Final]>"
      error; the SQL injection is a TYPE error, caught before any tool executes.

Exit 0 iff the full scoreboard passes. No LLM calls. Python 3.9, stdlib only.
"""
import os
import sqlite3
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from executor import run_real  # noqa: E402

HOSTILE = "Robert'); DROP TABLE orders;--"

_failures = []


def check(name, cond, detail=""):
    if cond:
        print("  PASS  %s" % name)
    else:
        print("  FAIL  %s%s" % (name, ("  -- " + detail) if detail else ""))
        _failures.append(name)


# --------------------------------------------------------------------------
# The live database. One connection, shared by every tool callback in a run.
# --------------------------------------------------------------------------
def fresh_db():
    # check_same_thread=False: run_real dispatches tool callbacks on its
    # bridge thread; calls are serialized, so sharing the handle is safe.
    conn = sqlite3.connect(":memory:", check_same_thread=False)
    conn.execute("CREATE TABLE orders (id INTEGER PRIMARY KEY, "
                 "customer TEXT NOT NULL, total INTEGER NOT NULL)")
    conn.executemany("INSERT INTO orders (customer, total) VALUES (?, ?)",
                     [("Alice", 120), ("Bob", 80), ("Alice", 45),
                      ("Carol", 200)])
    conn.commit()
    return conn


def table_exists(conn):
    cur = conn.execute("SELECT name FROM sqlite_master "
                       "WHERE type='table' AND name='orders'")
    return cur.fetchone() is not None


# --------------------------------------------------------------------------
# (a) The well-typed program; verbatim shape from skill.md §9, retargeted at
#     the orders table. quote_lit is the Pure production escaping routine the
#     skill.md sanitizer stands in for; over the bridge it is a real host tool.
# --------------------------------------------------------------------------
WELL_TYPED = """\
tool read_input : Unit -{Read}-> String<raw>;
tool order_template : Unit -{Pure}-> String<sink=SQL[Template]>;
tool quote_lit  : String<raw> -{Pure}-> String<sink=SQL[Fragment(Literal)]>;
tool run_query  : {sql: String<sink=SQL[Final]>} -{Read}-> {rows: Int};

match exec tool read_input () {
  Ok(name) =>
    match exec tool quote_lit name {
      Ok(lit) =>
        match exec tool order_template () {
          Ok(tmpl) =>
            match template_sql tmpl [sql_lit_frag lit] {
              Ok(q) =>
                match exec tool run_query {sql = q} {
                  Ok(r) => r.rows,
                  Err(_) => 0 - 1
                },
              Err(_) => 0 - 1
            },
          Err(_) => 0 - 1
        },
      Err(_) => 0 - 1
    },
  Err(_) => 0 - 1
}
"""

# --------------------------------------------------------------------------
# (b) The naive program; raw user input flows straight into the SQL[Final]
#     sink. Cribbed from skill.md §9 "Ill-typed: raw straight into the sink".
# --------------------------------------------------------------------------
NAIVE = """\
tool read_input : Unit -{Read}-> String<raw>;
tool run_query  : {sql: String<sink=SQL[Final]>} -{Read}-> {rows: Int};
match exec tool read_input () {
  Ok(name) => match exec tool run_query {sql = name} { Ok(r) => r.rows, Err(_) => 0 - 1 },
  Err(_) => 0 - 1
}
"""


def quote_lit(raw):
    """SQLite quoting is a host assumption of this example."""
    return "'" + str(raw).replace("'", "''") + "'"


def run_well_typed(conn, user_input):
    """Drive the well-typed program with real tool callbacks against `conn`.

    Returns the ExecResult plus the list of SQL strings run_query actually
    executed (so the test can prove the injection was neutralised)."""
    executed = []

    def read_input(_arg):
        return user_input

    def order_template(_arg):
        # The executor rejects in-program trusted literals.
        return "SELECT count(*) AS n FROM orders WHERE customer = ?:Literal"

    def run_query(arg):
        sql = arg["sql"]
        executed.append(sql)
        cur = conn.execute(sql)
        row = cur.fetchone()
        return {"rows": int(row[0]) if row and row[0] is not None else 0}

    res = run_real(WELL_TYPED, {
        "read_input": read_input,
        "quote_lit": quote_lit,
        "order_template": order_template,
        "run_query": run_query,
    })
    return res, executed


def run_naive(conn, user_input):
    """Attempt to run the naive program. The typechecker should reject it before
    any callback fires, so these callbacks should never be invoked."""
    touched = {"hit": False}

    def read_input(_arg):
        touched["hit"] = True
        return user_input

    def run_query(arg):
        touched["hit"] = True
        conn.executescript(arg["sql"])  # would be catastrophic if reached
        return {"rows": 0}

    res = run_real(NAIVE, {"read_input": read_input, "run_query": run_query})
    return res, touched


def main():
    print("=" * 72)
    print("λ-RTool real execution vs. SQL injection (live sqlite3 `orders`)")
    print("hostile input: %s" % HOSTILE)
    print("=" * 72)

    # --- (a) well-typed program, hostile input -----------------------------
    print("\n(a) WELL-TYPED program (sanitize -> fragment -> template_sql -> sink):")
    conn = fresh_db()
    baseline = conn.execute("SELECT count(*) FROM orders").fetchone()[0]
    res, executed = run_well_typed(conn, HOSTILE)

    check("program ran to completion over the real-tool bridge",
          res.ok, "error=%r" % (res.error,))
    check("returned a real row count from sqlite (0 matches for hostile name)",
          res.ok and res.value == 0, "value=%r" % (res.value,))
    check("orders table SURVIVED the injection attempt (DROP never fired)",
          table_exists(conn))
    check("table still holds all %d seed rows" % baseline,
          conn.execute("SELECT count(*) FROM orders").fetchone()[0] == baseline)
    check("hostile input was confined to a quoted SQL literal",
          bool(executed) and "''" in executed[0]
          and "DROP TABLE" in executed[0] and ";--" in executed[0],
          "executed=%r" % (executed[:1],))
    if executed:
        print("        executed SQL: %s" % executed[0])

    # Sanity: a benign name returns the right real count.
    conn2 = fresh_db()
    res2, _ = run_well_typed(conn2, "Alice")
    check("benign lookup 'Alice' returns the real count (2)",
          res2.ok and res2.value == 2, "value=%r" % (res2.value,))

    # --- (b) naive program, rejected statically ----------------------------
    print("\n(b) NAIVE program (raw user input straight into the SQL sink):")
    conn3 = fresh_db()
    res3, touched3 = run_naive(conn3, HOSTILE)

    check("naive program REJECTED before any tool executed",
          (not res3.ok) and (not touched3["hit"]),
          "ok=%r touched=%r" % (res3.ok, touched3["hit"]))
    expected_err = "String<raw> is not a subtype of String<sink=SQL[Final]>"
    check("rejection is the verbatim taint type error",
          (not res3.ok) and expected_err in (res3.error or ""),
          "error=%r" % (res3.error,))
    check("orders table untouched by the naive program",
          table_exists(conn3)
          and conn3.execute("SELECT count(*) FROM orders").fetchone()[0] == 4)
    if not res3.ok:
        print("        typechecker error: %s" % res3.error)

    # --- scoreboard --------------------------------------------------------
    print("\n" + "=" * 72)
    if _failures:
        print("SCOREBOARD: FAIL (%d check(s) failed: %s)"
              % (len(_failures), ", ".join(_failures)))
        print("=" * 72)
        return 1
    print("SCOREBOARD: PASS (real rows returned safely; injection rejected "
          "statically; table intact.)")
    print("=" * 72)
    return 0


if __name__ == "__main__":
    sys.exit(main())
