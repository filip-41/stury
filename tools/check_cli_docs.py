#!/usr/bin/env python3
"""Executable smoke check for documented CLI verbs and examples in docs/cli.md, docs/guide.md, and docs/stury.1."""

from __future__ import annotations

import argparse
import pathlib
import re
import subprocess
import sys
import tempfile

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
LEAK_TOKENS = (
    "tape.Fault",
    "Refusal{",
    "Allocator_Error",
    "Error_Kind.",
    "panic",
    "Segmentation",
)


def default_bin() -> pathlib.Path | None:
    for cand in (REPO_ROOT / "build" / "stury-minimal", REPO_ROOT / "build" / "stury"):
        if cand.is_file():
            return cand
    return None


def check_stderr_clean(label: str, stderr: str) -> None:
    for tok in LEAK_TOKENS:
        if tok in stderr:
            raise AssertionError(f"{label}: stderr leaked internal token {tok!r}: {stderr!r}")


def run_cmd(bin_path: pathlib.Path, label: str, args: list[str], *, stdin_data: bytes = b"", expect_rc: int = 0, expect_substr: str = "", expect_stderr_substr: str = "", cwd: pathlib.Path | None = None) -> str:
    res = subprocess.run([str(bin_path), *args], input=stdin_data, capture_output=True, cwd=cwd)
    out = res.stdout.decode("utf-8", errors="replace")
    err = res.stderr.decode("utf-8", errors="replace")
    check_stderr_clean(label, err)
    if res.returncode != expect_rc:
        raise AssertionError(f"{label}: exit={res.returncode} want={expect_rc}\nargs={args}\nstdout={out!r}\nstderr={err!r}")
    if expect_substr and expect_substr not in out:
        raise AssertionError(f"{label}: missing {expect_substr!r} in stdout={out!r}")
    if expect_stderr_substr and expect_stderr_substr not in err:
        raise AssertionError(f"{label}: missing {expect_stderr_substr!r} in stderr={err!r}")
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description="Smoke-test documented stury CLI examples.")
    ap.add_argument("--bin", type=pathlib.Path, default=default_bin(), help="Path to stury CLI binary")
    args = ap.parse_args()
    if args.bin is None or not args.bin.is_file():
        raise SystemExit("stury binary not found; build with `make build-cli-minimal` or pass --bin")

    bin_path = args.bin.resolve()
    print(f"== checking CLI docs against {bin_path}")

    # 1. Verify all 12 documented top-level verbs appear in `--help`.
    all_verbs = ("check", "fmt", "edit", "diff", "merge", "inspect", "schema", "config", "serve", "db", "completions", "help")
    help_out = run_cmd(bin_path, "help", ["--help"])
    for verb in all_verbs:
        if not re.search(rf"(?m)^\s*{re.escape(verb)}\b", help_out):
            raise AssertionError(f"--help missing documented verb {verb!r}:\n{help_out}")

    # Verify doc files exist and mention the core verbs.
    doc_verbs = {
        "docs/cli.md": all_verbs,
        "docs/stury.1": all_verbs,
        "docs/guide.md": ("check", "fmt", "edit", "diff", "merge", "inspect", "schema"),
    }
    for doc_name, verbs in doc_verbs.items():
        p = REPO_ROOT / doc_name
        if not p.is_file():
            raise AssertionError(f"missing doc file: {p}")
        text = p.read_text(encoding="utf-8")
        for verb in verbs:
            if not re.search(rf"\b{re.escape(verb)}\b", text):
                raise AssertionError(f"{doc_name} missing documented verb {verb!r}")

    # 2. Run representative documented CLI workflows in an isolated sandbox.
    with tempfile.TemporaryDirectory(prefix="stury-docs-smoke-") as tmp_str:
        tmp = pathlib.Path(tmp_str)
        data_json = tmp / "data.json"
        data2_json = tmp / "data2.json"
        base_json = tmp / "base.json"
        ours_json = tmp / "ours.json"
        theirs_json = tmp / "theirs.json"
        users_csv = tmp / "users.csv"
        cfg_toml = tmp / "config.toml"
        deploy_yaml = tmp / "deploy.yaml"
        page_html = tmp / "page.html"
        doc_xml = tmp / "doc.xml"
        schema_json = tmp / "schema.json"

        data_json.write_text('{"id":1,"name":"ada","items":[1,2,3]}\n', encoding="utf-8")
        data2_json.write_text('{"id":1,"name":"grace","items":[1,2,3]}\n', encoding="utf-8")
        base_json.write_text('{"a":1,"b":2}\n', encoding="utf-8")
        ours_json.write_text('{"a":10,"b":2}\n', encoding="utf-8")
        theirs_json.write_text('{"a":1,"b":20}\n', encoding="utf-8")
        users_csv.write_text("id,name,score\n1,ada,95\n2,bob,70\n", encoding="utf-8")
        cfg_toml.write_text('[server]\nhost = "localhost"\nport = 8080\n', encoding="utf-8")
        deploy_yaml.write_text("kind: Deployment\nmetadata:\n  name: web\n", encoding="utf-8")
        page_html.write_text('<!doctype html><html><body><p class="hi">hello</p></body></html>\n', encoding="utf-8")
        doc_xml.write_text('<catalog><book id="1"><title>Stury</title></book></catalog>\n', encoding="utf-8")
        schema_json.write_text('{"type":"object","required":["id","name"],"properties":{"id":{"type":"integer"},"name":{"type":"string"}}}\n', encoding="utf-8")

        checks = [
            ("jq -c", ["-c", ".name", str(data_json)], b"", 0, '"ada"'),
            ("sql", ["--infer", "--sql", "SELECT name FROM input WHERE score > 80", str(users_csv)], b"", 0, '"ada"'),
            ("sq", ["--sq", "input.metadata.name", str(deploy_yaml)], b"", 0, '"web"'),
            ("xpath", ["--xpath", "string(//title)", "-r", str(doc_xml)], b"", 0, "Stury"),
            ("css", ["--css", "p.hi", "-r", str(page_html)], b"", 0, "hello"),
            ("jsonpath", ["--jsonpath", "$.items[1]", str(data_json)], b"", 0, "2"),
            ("fmt toml->json", ["fmt", "--to", "json", str(cfg_toml)], b"", 0, '"localhost"'),
            ("edit", ["edit", ".id = 2", str(data_json)], b"", 0, '"id":2'),
            ("diff", ["diff", str(data_json), str(data2_json)], b"", 1, "grace"),
            ("merge", ["merge", str(base_json), str(ours_json), str(theirs_json)], b"", 0, '"a":10'),
            ("check ok", ["check", "--schema", str(schema_json), str(data_json)], b"", 0, ""),
            ("inspect", ["inspect", str(users_csv)], b"", 0, '"format": "csv"'),
            ("schema infer", ["schema", "infer", str(data_json)], b"", 0, '"properties"'),
            ("schema sample", ["schema", "sample", "--seed", "1", "--count", "1", "-c", str(schema_json)], b"", 0, "id"),
            ("help jq", ["help", "jq"], b"", 0, "jq"),
            ("help table", ["help", "table"], b"", 0, "markdown"),
            ("help plain", ["help", "plain"], b"", 0, "CSV"),
            ("help json-seq", ["help", "json-seq"], b"", 0, "JSON-seq"),
            ("help formats", ["help", "formats"], b"", 0, "json:jcs"),
            ("piped csv auto-detect", ["--infer", "-c", "map(select(.score > 80) | .name)"], b"id,name,score\n1,ada,95\n2,bob,70\n", 0, '["ada"]'),
        ]
        for label, cmd_args, stdin_data, rc, want in checks:
            run_cmd(bin_path, label, cmd_args, stdin_data=stdin_data, expect_rc=rc, expect_substr=want)
            print(f"  ok  {label}")

        # 3. `check --canonical-jcs` trailing-newline hint.
        run_cmd(
            bin_path,
            "jcs trailing newline hint",
            ["check", "--canonical-jcs"],
            stdin_data=b"{}\n",
            expect_rc=5,
            expect_stderr_substr="RFC 8785 JCS forbids trailing whitespace",
        )
        print("  ok  jcs trailing newline hint")

        # 3b. Smoke full `stury db` workflow (help, init, put, get, edit, index, query, search, sync, export, mv, rm, compact).
        db_dir = tmp / "smoke.stdb"
        sync_dir = tmp / "sync_src"
        export_dir = tmp / "export_out"
        sync_dir.mkdir()
        (sync_dir / "synced.yaml").write_text("service: api\nport: 8080\n", encoding="utf-8")

        db_checks = [
            ("help db", ["help", "db"], 0, "stury db init"),
            ("help db index", ["help", "db", "index"], 0, "stury db index add"),
            ("db init", ["db", "init", str(db_dir)], 0, ""),
            ("db put yaml", ["db", "put", str(db_dir), "deploy.yaml", str(deploy_yaml)], 0, ""),
            ("db put csv", ["db", "put", str(db_dir), "users.csv", str(users_csv), "--infer"], 0, ""),
            ("db get", ["db", "get", str(db_dir), "deploy", "--to", "json", "-c"], 0, '"kind":"Deployment"'),
            ("db edit", ["db", "edit", str(db_dir), "deploy", '.metadata.name = "api"'], 0, ""),
            ("db index add", ["db", "index", "add", str(db_dir), "idx_uid", "--file", "users", "--path", "id", "--unique"], 0, ""),
            ("db index ls", ["db", "index", "ls", str(db_dir), "-c"], 0, "idx_uid"),
            ("db query sql", ["db", "query", str(db_dir), "--sql", "SELECT name FROM users WHERE id = 1", "-c"], 0, '"ada"'),
            ("db query sql _files", ["db", "query", str(db_dir), "--sql", "SELECT path FROM _files ORDER BY path", "-c"], 0, "deploy.yaml"),
            ("db query sq", ["db", "query", str(db_dir), "--sq", "for u in sources.users where u.id == 1 { yield u.name }", "-c"], 0, '"ada"'),
            ("db search", ["db", "search", str(db_dir), "Deploym", "-c"], 0, "deploy.yaml"),
            ("db sync", ["db", "sync", str(db_dir), str(sync_dir), "-c"], 0, '"added":1'),
            ("db export --changed", ["db", "export", str(db_dir), str(export_dir), "--changed", "-c"], 0, '"exported":3'),
            ("db mv", ["db", "mv", str(db_dir), "deploy.yaml", "apps/deploy.yaml"], 0, ""),
            ("db index rm", ["db", "index", "rm", str(db_dir), "idx_uid"], 0, ""),
            ("db rm", ["db", "rm", str(db_dir), "apps/deploy.yaml"], 0, ""),
            ("db compact", ["db", "compact", str(db_dir), "-c"], 0, '"blobs_removed":'),
        ]
        for label, cmd_args, rc, want in db_checks:
            run_cmd(bin_path, label, cmd_args, expect_rc=rc, expect_substr=want)
            print(f"  ok  {label}")

        # 4. Smoke representative `docs/demo/files/` Quick examples from docs/cli.md.
        demo_checks = [
            ("demo sq services.yaml", ["--sq", "for s in input.services { yield { s.name, replicas: s.replicas } }", "docs/demo/files/services.yaml"], 0, "replicas"),
            ("demo sql cities.csv", ["--infer", "--sql", "SELECT country, SUM(population) AS total FROM input GROUP BY country", "--to", "markdown", "docs/demo/files/cities.csv"], 0, "country"),
            ("demo xpath feed.xml", ["--xpath", "--xpath-ns", "a=http://www.w3.org/2005/Atom", "//a:entry/a:title/text()", "docs/demo/files/feed.xml"], 0, ""),
            ("demo css page.html", ["--css", "a.story json{}", "docs/demo/files/page.html"], 0, ""),
            ("demo inspect cities.csv", ["inspect", "docs/demo/files/cities.csv"], 0, '"format": "csv"'),
            ("demo fmt table server.toml", ["fmt", "--to", "table", "docs/demo/files/server.toml"], 0, ""),
            ("demo edit config.jsonc", ["edit", ".port = 9090", "docs/demo/files/config.jsonc"], 0, "9090"),
            ("fmt properties", ["fmt", "--from", "properties"], 0, "a.b=1"),
            ("fmt lua", ["fmt", "--from", "lua"], 0, "return {"),
        ]
        for label, cmd_args, rc, want in demo_checks:
            stdin_b = None
            if label == "fmt properties":
                stdin_b = b"! app\na.b = 1\n"
            elif label == "fmt lua":
                stdin_b = b"return { a = 1 }\n"
            run_cmd(bin_path, label, cmd_args, stdin_data=stdin_b, expect_rc=rc, expect_substr=want, cwd=REPO_ROOT)
            print(f"  ok  {label}")

    print(f"== {len(checks) + 1 + len(db_checks) + len(demo_checks)} CLI doc smoke checks passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
