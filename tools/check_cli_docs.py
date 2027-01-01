#!/usr/bin/env python3
"""Executable smoke check for documented CLI verbs and workflows across docs/cli.md, docs/guide.md, and docs/stury.1."""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import subprocess
import sys
import tempfile

from _repo_checks import REPO_ROOT, read_def_symbols, read_mcp_tools
LEAK_TOKENS = (
    "panicked at",
    "RUST_BACKTRACE",
    "thread 'main' panicked",
    "Segmentation fault",
    "ParseErrorKind::",
    "WriteError::",
)


def default_bin() -> pathlib.Path | None:
    for cand in (
        REPO_ROOT / "target" / "release-cli" / "stury",
        REPO_ROOT / "target" / "release" / "stury",
        REPO_ROOT / "target" / "debug" / "stury",
        REPO_ROOT / "target" / "release-cli" / "stury.exe",
        REPO_ROOT / "target" / "debug" / "stury.exe",
    ):
        if cand.is_file():
            return cand
    return None


def check_stderr_clean(label: str, stderr: str) -> None:
    for tok in LEAK_TOKENS:
        if tok in stderr:
            raise AssertionError(
                f"{label}: stderr leaked internal token {tok!r}: {stderr!r}"
            )


def run_cmd(
    bin_path: pathlib.Path,
    label: str,
    args: list[str],
    *,
    stdin_data: bytes = b"",
    expect_rc: int = 0,
    expect_substr: str = "",
    expect_stderr_substr: str = "",
    cwd: pathlib.Path | None = None,
) -> str:
    res = subprocess.run(
        [str(bin_path), *args], input=stdin_data, capture_output=True, cwd=cwd
    )
    out = res.stdout.decode("utf-8", errors="replace")
    err = res.stderr.decode("utf-8", errors="replace")
    check_stderr_clean(label, err)
    if res.returncode != expect_rc:
        raise AssertionError(
            f"{label}: exit={res.returncode} want={expect_rc}\nargs={args}\nstdout={out!r}\nstderr={err!r}"
        )
    if expect_substr and expect_substr not in out:
        raise AssertionError(f"{label}: missing {expect_substr!r} in stdout={out!r}")
    if expect_stderr_substr and expect_stderr_substr not in err:
        raise AssertionError(
            f"{label}: missing {expect_stderr_substr!r} in stderr={err!r}"
        )
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description="Smoke-test documented stury CLI examples.")
    ap.add_argument(
        "--bin",
        type=pathlib.Path,
        default=default_bin(),
        help="Path to stury CLI binary",
    )
    args = ap.parse_args()
    if args.bin is None or not args.bin.is_file():
        raise SystemExit(
            "stury binary not found; build with `cargo build --bin stury` or pass --bin"
        )

    bin_path = args.bin.resolve()
    print(f"== checking CLI docs against {bin_path}")

    # 1. Verify documented top-level verbs appear in `--help` and key doc files.
    all_verbs = (
        "validate",
        "check",
        "fmt",
        "edit",
        "patch",
        "rewrite",
        "diff",
        "merge",
        "inspect",
        "outline",
        "anonymize",
        "synth",
        "pipeline",
        "schema",
        "config",
        "db",
        "repl",
        "serve",
        "mcp",
        "lsp",
        "completions",
        "help",
    )
    help_out = run_cmd(bin_path, "help", ["--help"])
    if len(help_out.splitlines()) > 55:
        raise AssertionError(
            f"--help exceeded 55 lines ({len(help_out.splitlines())}):\n{help_out}"
        )
    for verb in all_verbs:
        if not re.search(rf"(?m)(?:^\s*|\|\s*){re.escape(verb)}\b", help_out):
            raise AssertionError(f"--help missing documented verb {verb!r}:\n{help_out}")

    def parse_str_slice(src: str, const_name: str) -> list[str]:
        m = re.search(
            rf"pub\(crate\)\s+const\s+{const_name}:\s*&\[&str\]\s*=\s*&\[(.*?)\];",
            src,
            re.S,
        )
        if not m:
            raise AssertionError(f"could not locate {const_name}")
        return re.findall(r'"([^"]+)"', m.group(1))

    # 1b. Verify every HELP_TOPICS entry is advertised in MORE HELP: and docs/cli.md help table.
    help_rs = (REPO_ROOT / "src" / "cli" / "args" / "help.rs").read_text(encoding="utf-8")
    mod_rs = (REPO_ROOT / "src" / "cli" / "args" / "mod.rs").read_text(encoding="utf-8")
    help_topics = parse_str_slice(help_rs, "HELP_TOPICS")
    if "MORE HELP:" not in help_out:
        raise AssertionError(f"--help missing 'MORE HELP:' block:\n{help_out}")
    more_help_block = help_out.split("MORE HELP:", 1)[1]
    cli_md = (REPO_ROOT / "docs" / "cli.md").read_text(encoding="utf-8")
    m_help_row = re.search(r"(?m)^\| `help` \|.*$", cli_md)
    if not m_help_row:
        raise AssertionError("docs/cli.md missing | `help` | table row")
    m_help_syn = re.search(r"(?m)^stury help \[.*$", cli_md)
    if not m_help_syn:
        raise AssertionError("docs/cli.md missing `stury help [...]` synopsis line")
    cli_md_help_scope = m_help_syn.group(0) + "\n" + m_help_row.group(0)
    for topic in help_topics:
        if not re.search(rf"(?<![\w-]){re.escape(topic)}(?![\w-])", more_help_block):
            raise AssertionError(
                f"--help MORE HELP: block missing HELP_TOPICS entry {topic!r}:\n{more_help_block}"
            )
        if not re.search(rf"(?<![\w-]){re.escape(topic)}(?![\w-])", cli_md_help_scope):
            raise AssertionError(
                f"docs/cli.md help synopsis/row missing HELP_TOPICS entry {topic!r}"
            )

    # 1c. Verify every subcommand help page includes USAGE:, EXAMPLES:, and EXIT CODES:.
    subcmd_help_pages = tuple(v for v in all_verbs if v != "help") + ("follow",)
    for page in subcmd_help_pages:
        page_out = run_cmd(bin_path, f"help {page}", ["help", page])
        for section in ("USAGE:", "EXAMPLES:", "EXIT CODES:"):
            if section not in page_out:
                raise AssertionError(
                    f"'stury help {page}' missing {section!r}:\n{page_out}"
                )
        if page == "follow":
            dash_out = run_cmd(bin_path, "--follow --help", ["--follow", "--help"])
        else:
            dash_out = run_cmd(bin_path, f"{page} --help", [page, "--help"])
        if dash_out != page_out:
            raise AssertionError(f"'{page} --help' diverged from 'stury help {page}'")

    # 1d. Verify all non-subcommand topics (languages, guides, formats, exit-codes, all).
    non_subcmd_topics = [t for t in help_topics if t not in subcmd_help_pages]
    for topic in non_subcmd_topics:
        tout = run_cmd(bin_path, f"help {topic}", ["help", topic])
        if not tout.strip():
            raise AssertionError(f"'stury help {topic}' produced empty output")
        if topic in ("ci", "streaming", "joins"):
            for section in ("EXAMPLES:", "EXIT CODES:", "SEE ALSO:"):
                if section not in tout:
                    raise AssertionError(
                        f"'stury help {topic}' missing {section!r}:\n{tout}"
                    )

    # 1e. Verify sub-subcommand help for db and schema in both CLI forms (plus negative routing).
    sub_groups = (
        ("db", parse_str_slice(mod_rs, "DB_SUBCMDS")),
        ("schema", parse_str_slice(mod_rs, "SCHEMA_SUBCMDS")),
    )
    for parent, subs in sub_groups:
        parent_out = run_cmd(bin_path, f"help {parent}", ["help", parent])
        for sub in subs:
            expected_hdr = f"stury {parent} {sub} - "
            for label, cmd in (
                (f"{parent} {sub} --help", [parent, sub, "--help"]),
                (f"help {parent} {sub}", ["help", parent, sub]),
            ):
                out = run_cmd(bin_path, label, cmd)
                if not out.startswith(expected_hdr):
                    raise AssertionError(
                        f"'{label}' did not start with {expected_hdr!r}:\n{out}"
                    )
                if out == parent_out:
                    raise AssertionError(f"'{label}' returned parent help unchanged")
                for section in ("USAGE:", "EXAMPLES:", "EXIT CODES:"):
                    if section not in out:
                        raise AssertionError(f"'{label}' missing {section!r}:\n{out}")

    idx_create_out = run_cmd(
        bin_path, "db index create --help", ["db", "index", "create", "--help"]
    )
    if not idx_create_out.startswith("stury db index - "):
        raise AssertionError(f"unexpected db index create --help:\n{idx_create_out}")
    help_idx_create_out = run_cmd(
        bin_path, "help db index create", ["help", "db", "index", "create"]
    )
    if help_idx_create_out != idx_create_out:
        raise AssertionError("'help db index create' diverged from 'db index create --help'")

    for label, cmd, want_err in (
        ("db unknown --help", ["db", "unknown", "--help"], "unknown db subcommand"),
        ("schema unknown --help", ["schema", "unknown", "--help"], "unknown schema subcommand"),
        ("help db unknown", ["help", "db", "unknown"], "unknown db subcommand"),
        ("help schema unknown", ["help", "schema", "unknown"], "unknown schema subcommand"),
        ("help db index bogus", ["help", "db", "index", "bogus"], "unknown db index subcommand"),
        ("help ci bogus", ["help", "ci", "bogus"], "unexpected argument 'bogus' in help command"),
        ("help --bogus", ["help", "--bogus"], "invalid option '--bogus' in help command"),
    ):
        run_cmd(bin_path, label, cmd, expect_rc=2, expect_stderr_substr=want_err)

    doc_verbs = {
        "docs/cli.md": all_verbs,
        "docs/stury.1": all_verbs,
        "STABILITY.md": all_verbs,
        "docs/guide.md": ("validate", "convert", "edit", "diff", "merge", "schema"),
    }
    for doc_name, verbs in doc_verbs.items():
        p = REPO_ROOT / doc_name
        if not p.is_file():
            raise AssertionError(f"missing doc file: {p}")
        text = p.read_text(encoding="utf-8")
        for verb in verbs:
            if not re.search(rf"\b{re.escape(verb)}\b", text):
                raise AssertionError(f"{doc_name} missing documented verb {verb!r}")

    # 1f. Anti-drift: C ABI symbols, MCP tools, public Cargo features, and banned leakage markers.
    capi_md = (REPO_ROOT / "docs" / "capi.md").read_text(encoding="utf-8")
    def_syms = read_def_symbols()
    if not def_syms:
        raise AssertionError("bindings/c/stury.def: no stury_* symbols found")
    missing_capi = [sym for sym in def_syms if not re.search(rf"\b{re.escape(sym)}\b", capi_md)]
    if missing_capi:
        raise AssertionError(f"docs/capi.md missing C ABI symbol(s): {missing_capi}")

    mcp_tools, server_json_tools = read_mcp_tools(REPO_ROOT)
    if not mcp_tools:
        raise AssertionError("src/cli/serve.rs: MCP_TOOLS_JSON has no tools")
    mcp_md = (REPO_ROOT / "docs" / "guides" / "mcp.md").read_text(encoding="utf-8")
    stury_1_plain = re.sub(r"\\f(?:[A-Z]|\(..)", "", (REPO_ROOT / "docs" / "stury.1").read_text(encoding="utf-8"))
    for tool in mcp_tools:
        tool_re = rf"\b{re.escape(tool)}\b"
        for doc_label, doc_text in (("docs/guides/mcp.md", mcp_md), ("docs/cli.md", cli_md), ("docs/stury.1", stury_1_plain)):
            if not re.search(tool_re, doc_text):
                raise AssertionError(f"{doc_label} missing MCP tool {tool!r}")
        if tool not in server_json_tools:
            raise AssertionError(f"server.json missing MCP tool {tool!r}")

    cargo_toml = (REPO_ROOT / "Cargo.toml").read_text(encoding="utf-8")
    m_feat = re.search(r"(?ms)^\[features\]\n(.*?)(?=^\[|\Z)", cargo_toml)
    if not m_feat:
        raise AssertionError("Cargo.toml: could not locate [features] section")
    pub_features = [
        name
        for name in re.findall(r"(?m)^([A-Za-z0-9_-]+)\s*=", m_feat.group(1))
        if name != "default" and not name.startswith("__")
    ]
    if not pub_features:
        raise AssertionError("Cargo.toml: no public features found")
    arch_md = (REPO_ROOT / "docs" / "architecture.md").read_text(encoding="utf-8")
    missing_feats = [f for f in pub_features if f"`{f}`" not in arch_md]
    if missing_feats:
        raise AssertionError(f"docs/architecture.md missing public Cargo feature(s): {missing_feats}")

    banned_re = re.compile(
        r"Before \| After|than baseline|deferred from v1|MARKUP_TREE|FlatKll<|ffi_guard!|test_wt\d+|Phase [0-9]|Tier [AB]"
    )
    scan_paths: list[pathlib.Path] = [
        REPO_ROOT / "README.md",
        REPO_ROOT / "SECURITY.md",
        REPO_ROOT / "CONTRIBUTING.md",
        REPO_ROOT / "STABILITY.md",
        REPO_ROOT / "CHANGELOG.md",
        REPO_ROOT / "docs" / "stury.1",
        REPO_ROOT / "src" / "cli" / "args" / "help.rs",
        REPO_ROOT / "src" / "cli" / "completions.rs",
    ]
    scan_paths.extend(sorted((REPO_ROOT / "docs").rglob("*.md")))
    scan_paths.extend(sorted((REPO_ROOT / "bindings").glob("*/README.md")))
    scan_paths.extend(sorted((REPO_ROOT / "crates").glob("*/README.md")))
    leaks: list[str] = []
    for sp in scan_paths:
        if not sp.is_file():
            continue
        for lineno, line in enumerate(sp.read_text(encoding="utf-8").splitlines(), 1):
            # Allow verbatim SQL expand/backfill/contract comments emitted by `stury schema migrate`.
            if line.lstrip().startswith("-- Phase ") and sp.name == "schemas-and-evolution.md":
                continue
            hit = banned_re.search(line)
            if hit:
                leaks.append(f"{sp.relative_to(REPO_ROOT)}:{lineno}: {hit.group(0)!r}")
    if leaks:
        raise AssertionError("banned process-leakage marker(s) found:\n" + "\n".join(leaks))

    # 2. Run representative documented CLI workflows in an isolated temp dir.
    with tempfile.TemporaryDirectory(prefix="stury-docs-smoke-") as tmp_str:
        tmp = pathlib.Path(tmp_str)
        fixtures = {
            "data.json": '{"id":1,"name":"ada","items":[1,2,3]}\n',
            "data2.json": '{"id":1,"name":"grace","items":[1,2,3]}\n',
            "base.json": '{"a":1,"b":2}\n',
            "ours.json": '{"a":10,"b":2}\n',
            "theirs.json": '{"a":1,"b":20}\n',
            "users.csv": "id,name,score\n1,ada,95\n2,bob,70\n",
            "config.toml": '[server]\nhost = "localhost"\nport = 8080\n',
            "deploy.yaml": "kind: Deployment\nmetadata:\n  name: web\n",
            "page.html": '<!doctype html><html><body><p class="hi">hello</p></body></html>\n',
            "doc.xml": '<catalog><book id="1"><title>Stury</title></book></catalog>\n',
            "doc.md": "# Guide\n\n```rust\nfn main() {}\n```\n\nSee [home](https://example.com).\n",
            "schema.json": '{"type":"object","required":["id","name"],"properties":{"id":{"type":"integer"},"name":{"type":"string"}}}\n',
        }
        for fname, body in fixtures.items():
            (tmp / fname).write_text(body, encoding="utf-8")
        f = lambda name: str(tmp / name)  # noqa: E731

        checks = [
            ("jq -c", ["--jq", "-c", ".name", f("data.json")], b"", 0, '"ada"'),
            ("sql", ["--sql", "SELECT name FROM input WHERE score > 80", f("users.csv")], b"", 0, "ada"),
            ("sq", ["--sq", "input.metadata.name", f("deploy.yaml")], b"", 0, '"web"'),
            ("xpath", ["--xpath", "string(//title)", "-r", f("doc.xml")], b"", 0, "Stury"),
            ("css", ["--css", "p.hi", "-r", f("page.html")], b"", 0, "hello"),
            ("jsonpath", ["--jsonpath", "$.items[1]", f("data.json")], b"", 0, "2"),
            ("fmt toml->json", ["fmt", "--to", "json", f("config.toml")], b"", 0, '"localhost"'),
            ("edit", ["edit", "--jq", ".id = 2", f("data.json")], b"", 0, '"id":2'),
            ("diff", ["diff", f("data.json"), f("data2.json")], b"", 1, "grace"),
            ("merge", ["merge", f("base.json"), f("ours.json"), f("theirs.json")], b"", 0, '"a":10'),
            ("check ok", ["check", "--schema", f("schema.json"), f("data.json")], b"", 0, ""),
            ("inspect", ["inspect", f("users.csv")], b"", 0, "csv"),
            ("schema infer", ["schema", "infer", f("data.json")], b"", 0, '"properties"'),
            ("completions bash", ["completions", "bash"], b"", 0, "stury"),
            ("md-view code sql", ["--md-view", "code", "--sql", "SELECT lang FROM _", f("doc.md")], b"", 0, "rust"),
            ("md-view links fmt csv", ["fmt", "--md-view", "links", "--to", "csv", f("doc.md")], b"", 0, "https://example.com"),
            ("help formats", ["help", "formats"], b"", 0, "json"),
            ("piped json jq", ["--jq", "-c", ".name"], b'{"name":"ada"}\n', 0, '"ada"'),
        ]
        for label, cmd_args, stdin_data, rc, want in checks:
            run_cmd(bin_path, label, cmd_args, stdin_data=stdin_data, expect_rc=rc, expect_substr=want)
            print(f"  ok  {label}")

        # 2b. Verify `stury config schema` matches published docs/schemas/stury.schema.json.
        cli_schema_raw = run_cmd(bin_path, "config schema", ["config", "schema"])
        doc_schema_path = REPO_ROOT / "docs/schemas/stury.schema.json"
        cli_schema = json.loads(cli_schema_raw)
        doc_schema = json.loads(doc_schema_path.read_text(encoding="utf-8"))
        if cli_schema != doc_schema:
            raise AssertionError(
                "docs/schemas/stury.schema.json is out of sync with `stury config schema`"
            )
        print("  ok  config schema == docs/schemas/stury.schema.json")

        # 3. Smoke `stury db` workflow (init, import, export, status, verify, index, compact).
        db_dir = tmp / "smoke.dbsty"
        db_checks = [
            ("db init", ["db", "init", str(db_dir)], 0, ""),
            ("db import csv", ["db", "import", str(db_dir), "users", f("users.csv"), "--key", "id"], 0, ""),
            ("db export json", ["db", "export", str(db_dir), "users", "--to", "json"], 0, "ada"),
            ("db status", ["db", "status", str(db_dir)], 0, "users"),
            ("db verify", ["db", "verify", str(db_dir)], 0, ""),
            ("db index create", ["db", "index", "create", str(db_dir), "users", "idx_name", "--cols", "name", "--secondary"], 0, ""),
            ("db index list", ["db", "index", "list", str(db_dir)], 0, "idx_name"),
            ("db compact", ["db", "compact", str(db_dir)], 0, ""),
        ]
        for label, cmd_args, rc, want in db_checks:
            run_cmd(bin_path, label, cmd_args, expect_rc=rc, expect_substr=want)
            print(f"  ok  {label}")

    print(f"== {len(checks) + len(db_checks)} CLI doc smoke checks passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
