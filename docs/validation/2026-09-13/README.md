# Validation record (2026-09-13)

Base commit: `f4dd44224ae54d2b05034daa1665dcba2881c9ce`, with uncommitted changes. Toolchain: OCaml 5.4.0, Dune 3.21.0, Python 3.14.7. All final commands below exited 0.

| Command | Result | Saved output |
|---|---|---|
| `opam exec -- dune runtest --force lambda-rtool/test neodymem/test/unit` | 1,019 tests, 42 suites passed | [OCaml log](ocaml-tests.log) |
| `opam exec -- dune exec neodymem/test/falsifier/falsifier_main.exe -- test 'i_atms.*'` | 11 groups passed; other groups skipped | [ATMS log](atms-falsifiers.log) |
| `python3 -m unittest discover -s research/p8_applicability -v` | 22 tests passed | [Python log](python-tests.log) |
| `python3 research/p8_applicability/experiment.py --out /tmp/memlambda-p8-verified.json` followed by `cmp research/p8_applicability/last_run.json /tmp/memlambda-p8-verified.json` | Exact reproduction | [Saved P8 result](../../../research/p8_applicability/last_run.json) |

The OCaml run required local Unix socket access. An earlier sandboxed run failed seven socket tests with `EPERM`; the successful command above was then rerun with that access. An uppercase falsifier filter initially selected no tests; the lowercase command above is the verified invocation. Neither earlier failure was a passing result.

## Release redactions

The public logs use `~/memlambda` for the checkout. The nine benchmark
JSON files in the release use a placeholder hostname, with all measurements
unchanged. The manifest below retains the original September hashes and
applies only to that historical snapshot.

## Tested input identity

[test-inputs.sha256](test-inputs.sha256) lists 331 file hashes. Its own SHA-256 is `16ed0613bc2c29304bc4ac8d9e5971054f5fca95e0772bb669f77013e8a7397e`.

The inventory is the sorted unique output of `git ls-files --cached --others --exclude-standard` scoped to `lambda-rtool`, `neodymem`, `agent`, `research/p8_applicability`, `dune`, `dune-project`, and `dune-workspace`. Exclude Markdown, hidden path components, `_build` and `__pycache__`. Hash every remaining existing file as SHA-256 of its exact bytes. Each manifest line is the lowercase hash, two spaces, relative path and LF; sort by relative path. Record missing tracked inputs separately in [missing-tracked-inputs.txt](missing-tracked-inputs.txt). The pre-existing deletion of `lambda-rtool/test/test_boundary.ml` is retained. `.env`, credentials and unrelated research are excluded.

From the repository root, verify the captured files with:

```sh
sha256sum -c docs/validation/2026-09-13/test-inputs.sha256
sha256sum docs/validation/2026-09-13/test-inputs.sha256
```

This manifest identifies files, not proof coverage. It includes existing agent files for identity without asserting their benchmark suites were run. It excludes this report and Markdown contracts to avoid self-referential hashes. Recompute the scoped inventory to detect added or removed inputs; checking listed hashes alone does not detect new files. The package build toolchain is recorded above, not vendored by the manifest.

See [PLAN_PROGRESS.md](../../PLAN_PROGRESS.md#final-review-findings) for five unresolved source-review findings. Passing tests do not establish ATMS cold-publication atomicity, snapshot lifetime safety, complete shutdown behavior, the full crash matrix, or any calculus theorem.
