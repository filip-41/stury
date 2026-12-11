package cli_tests

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
import "stury:cli"
import "stury:engine"
import "stury:testkit"

@(private = "file")
walk_put_file :: proc(t: ^testing.T, root, rel, content: string, alloc := context.allocator) {
	p := join_path(t, root, rel, alloc)
	defer delete(p, alloc)
	dir := os.dir(p)
	if dir != "" && dir != "." && !os.exists(dir) {
		merr := os.make_directory_all(dir)
		testing.expectf(t, merr == nil || merr == .Exist, "mkdir %s failed: %v", dir, merr)
	}
	werr := os.write_entire_file(p, transmute([]u8)content)
	testing.expectf(t, werr == nil, "write %s failed: %v", p, werr)
}

@(private = "file")
walk_read_file :: proc(t: ^testing.T, root, rel: string, alloc := context.allocator) -> string {
	p := join_path(t, root, rel, alloc)
	defer delete(p, alloc)
	b, rerr := os.read_entire_file(p, alloc)
	testing.expectf(t, rerr == nil, "read %s failed: %v", p, rerr)
	return string(b)
}

@(test)
walk_glob_matcher_unit :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Basic wildcards: *, ?, [...]
	testing.expect(t, cli.glob_match("*.json", "a.json", false))
	testing.expect(t, !cli.glob_match("*.json", "d/a.json", false))
	testing.expect(t, cli.glob_match("?.json", "a.json", false))
	testing.expect(t, !cli.glob_match("?.json", "ab.json", false))
	testing.expect(t, !cli.glob_match("?", "/", false))

	// Character classes: ranges, negation (! and ^), leading literal ']', unclosed literal '['
	testing.expect(t, cli.glob_match("[a-c].json", "b.json", false))
	testing.expect(t, !cli.glob_match("[a-c].json", "d.json", false))
	testing.expect(t, cli.glob_match("[!a-c].json", "d.json", false))
	testing.expect(t, !cli.glob_match("[!a-c].json", "b.json", false))
	testing.expect(t, cli.glob_match("[^a-c].json", "z.json", false))
	testing.expect(t, cli.glob_match("[]a].json", "].json", false))
	testing.expect(t, cli.glob_match("[]a].json", "a.json", false))
	testing.expect(t, cli.glob_match("[abc", "[abc", false))
	testing.expect(t, !cli.glob_match("[a/b]", "/", false))

	// Segment-bounded ** vs regular *
	testing.expect(t, cli.glob_match("**/b.json", "b.json", false))
	testing.expect(t, cli.glob_match("**/b.json", "x/y/b.json", false))
	testing.expect(t, !cli.glob_match("**/b.json", "xb.json", false))
	testing.expect(t, cli.glob_match("a/**", "a/b.json", false))
	testing.expect(t, cli.glob_match("a/**", "a/b/c.json", false))
	testing.expect(t, !cli.glob_match("a/**", "a", false))
	testing.expect(t, cli.glob_match("a/**/b", "a/b", false))
	testing.expect(t, cli.glob_match("a/**/b", "a/x/b", false))
	testing.expect(t, cli.glob_match("a/**/b", "a/x/y/b", false))
	testing.expect(t, cli.glob_match("**/a/**", "a/b", false))
	testing.expect(t, cli.glob_match("**/a/**", "x/a/y/z", false))
	testing.expect(t, cli.glob_match("a/*/**/b", "a/x/b", false))
	testing.expect(t, cli.glob_match("a/*/**/b", "a/x/y/b", false))
	// Non-segment-bounded ** behaves like regular * (does not cross '/')
	testing.expect(t, cli.glob_match("a**b", "axyb", false))
	testing.expect(t, !cli.glob_match("a**b", "ax/yb", false))
	testing.expect(t, cli.glob_match("**.json", "x.json", false))
	testing.expect(t, !cli.glob_match("**.json", "d/x.json", false))
	testing.expect(t, !cli.glob_match("a/**b", "a/x/yb", false))
	testing.expect(t, cli.glob_match("a/**b", "a/yb", false))

	// Escapes and case sensitivity
	testing.expect(t, cli.glob_match(`\#a.json`, "#a.json", false))
	testing.expect(t, cli.glob_match(`\!a.json`, "!a.json", false))
	testing.expect(t, cli.glob_match(`a\ `, "a ", false))
	testing.expect(t, !cli.glob_match("*.JSON", "a.json", false))
	testing.expect(t, cli.glob_match("*.JSON", "a.json", true))
	testing.expect(t, cli.glob_match("[a-z].json", "M.json", true))
	testing.expect(t, !cli.glob_match("[a-z].json", "M.json", false))

	// glob_of & glob_matches: anchored, unanchored, negated, dir_only
	g_unanch := cli.glob_of("*.json")
	testing.expect(t, !g_unanch.anchored && !g_unanch.negated && !g_unanch.dir_only)
	testing.expect(t, cli.glob_matches(g_unanch, "a/b/c.json", false, false))

	g_anch := cli.glob_of("/a.json")
	testing.expect(t, g_anch.anchored && !g_anch.negated && !g_anch.dir_only)
	testing.expect(t, cli.glob_matches(g_anch, "a.json", false, false))
	testing.expect(t, !cli.glob_matches(g_anch, "sub/a.json", false, false))

	g_dir := cli.glob_of("build/")
	testing.expect(t, !g_dir.anchored && g_dir.dir_only)
	testing.expect(t, cli.glob_matches(g_dir, "build", true, false))
	testing.expect(t, cli.glob_matches(g_dir, "sub/build", true, false))
	testing.expect(t, !cli.glob_matches(g_dir, "build", false, false))

	g_anch_dir := cli.glob_of("/build/")
	testing.expect(t, g_anch_dir.anchored && g_anch_dir.dir_only)
	testing.expect(t, cli.glob_matches(g_anch_dir, "build", true, false))
	testing.expect(t, !cli.glob_matches(g_anch_dir, "sub/build", true, false))

	g_neg := cli.glob_of("!keep.json")
	testing.expect(t, g_neg.negated && !g_neg.anchored)
	testing.expect(t, cli.glob_matches(g_neg, "sub/keep.json", false, false))

	// Empty / degenerate patterns match nothing
	testing.expect(t, !cli.glob_matches(cli.glob_of("/"), "a", false, false))
	testing.expect(t, !cli.glob_matches(cli.glob_of("!"), "a", false, false))

	// Adversarial multi-star and multi-globstar patterns must finish in microseconds (O(|p|*|s|)), never O(2^n).
	t0 := time.tick_now()
	testing.expect(t, !cli.glob_match("*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", false))
	testing.expect(t, !cli.glob_match("**/a/**/a/**/a/**/a/**/a/**/a/**/a/**/a/**/b", "a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/c", false))
	testing.expect(t, !cli.glob_match("**/**/**/**/**/**/**/**/**/x*x*x*x*x*y", "x/x/x/x/x/x/x/x/x/xxxxxxxxxxxxxxxxxxxxxxxx", false))
	elapsed := time.tick_since(t0)
	testing.expectf(t, elapsed < 200 * time.Millisecond, "adversarial glob_match took too long: %v", elapsed)

	// Multi-segment + single-segment wildcard combinations.
	testing.expect(t, cli.glob_match("**/a*b/c*d", "a1b/c2x/a3b/c4d", false))
	testing.expect(t, cli.glob_match("a/**/b*c/d", "a/b1c/x/b2c/d", false))
	testing.expect(t, cli.glob_match("**/a*b/c", "a1b2b/c", false))
	testing.expect(t, !cli.glob_match("*a", "a/a", false))
	testing.expect(t, !cli.glob_match("a/*", "a/b/c", false))
}

@(test)
walk_recursive_and_byte_order :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	// Byte order: '.' (46), '-' (45), '/' (47), 'B' (66), 'a' (97), 0xC3 ('é')
	// Expected order: .hidden.json, .sub/h.json, B.json, a-b.json, a.json, a/x.json, é.json
	walk_put_file(t, dir, ".hidden.json", `{"k":"dot"}`)
	walk_put_file(t, dir, ".sub/h.json", `{"k":"dotsub"}`)
	walk_put_file(t, dir, "B.json", `{"k":"B"}`)
	walk_put_file(t, dir, "a-b.json", `{"k":"a-b"}`)
	walk_put_file(t, dir, "a.json", `{"k":"a"}`)
	walk_put_file(t, dir, "a/x.json", `{"k":"a/x"}`)
	walk_put_file(t, dir, "é.json", `{"k":"utf8"}`)
	// Unsupported extensions & unsupported compression suffixes are skipped.
	walk_put_file(t, dir, "readme.txt", "not json")
	walk_put_file(t, dir, "archive.json.xz", "not read")

	{
		r := invoke({"-r", ".k", dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stderr, "")
		testing.expect_value(t, r.stdout, "dot\ndotsub\nB\na-b\na\na/x\nutf8\n")
	}

	// Trailing slash on directory arg does not produce double slash in input_filename.
	dir_slash := strings.concatenate({dir, "/"}); defer delete(dir_slash)
	{
		r := invoke({"-r", "input_filename", dir_slash}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, !strings.contains(r.stdout, "//"), r.stdout)
	}

	// Duplicate directory arguments are NOT deduplicated.
	{
		r := invoke({"-c", ".k", dir, dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		lines := strings.split(strings.trim_space(r.stdout), "\n"); defer delete(lines)
		testing.expect_value(t, len(lines), 14)
	}

	// Empty directory does not fall back to stdin.
	empty_dir := make_tmp_dir(t); defer drop_tmp_dir(empty_dir)
	walk_put_file(t, empty_dir, "notes.txt", "ignored by ext")
	{
		r := invoke_str({".", empty_dir}, `{"from":"stdin"}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "")
		testing.expect(t, strings.contains(r.stderr, "no supported files matched"), r.stderr)
	}
	{
		r := invoke_str({"-s", "-c", ".", empty_dir}, `{"from":"stdin"}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "[]\n")
	}
	{
		r := invoke_str({"-e", ".", empty_dir}, `{"from":"stdin"}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 4)
		testing.expect_value(t, r.stdout, "")
	}
}

@(test)
walk_globs_include_exclude_and_from :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	walk_put_file(t, dir, "aa.json", `{"id":"aa"}`)
	walk_put_file(t, dir, "ab.json", `{"id":"ab"}`)
	walk_put_file(t, dir, "b.json", `{"id":"b"}`)
	walk_put_file(t, dir, "cfg.conf", `{"id":"conf"}`)
	walk_put_file(t, dir, "data.yaml", "id: yaml\n")
	walk_put_file(t, dir, "items.toml", "id = \"toml\"\n")
	walk_put_file(t, dir, "rows.csv", "id\ncsv\n")
	walk_put_file(t, dir, "stream.ndjson", "{\"id\":\"nd1\"}\n{\"id\":\"nd2\"}\n")
	walk_put_file(t, dir, "s/c1.json", `{"id":"c1"}`)
	walk_put_file(t, dir, "s/d1.json", `{"id":"d1"}`)
	walk_put_file(t, dir, "deep/s/e1.json", `{"id":"e1"}`)

	// Positive -g overrides extension filter.
	{
		r := invoke({"-r", "-g", "*.conf", ".id", dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "conf\n")
	}

	// Short attached -gPAT and long --glob=PAT forms.
	{
		r := invoke({"-r", "-g*.conf", "--glob=ab.json", ".id", dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "ab\nconf\n")
	}

	// Negative dir-only glob prunes matching directories while keeping default extension filter.
	{
		r := invoke({"-r", "-g", "!s/", "-g", "!rows.csv", ".id", dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "aa\nab\nb\nyaml\ntoml\nnd1\nnd2\n")
	}

	// ** combined with exclusion.
	{
		r := invoke({"-r", "-g", "**/s/*.json", "-g", "!c*", ".id", dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "e1\nd1\n")
	}

	// Last-match-wins re-inclusion.
	{
		r := invoke({"-r", "-g", "*.json", "-g", "!a*", "-g", "ab.json", "-g", "!s/", ".id", dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "ab\nb\n")
	}

	// Explicit named file is unaffected by -g exclusions.
	explicit_p := join_path(t, dir, "aa.json"); defer delete(explicit_p)
	{
		r := invoke({"-r", "-g", "!*.json", ".id", explicit_p}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "aa\n")
	}

	// --from filters walked directories by format.
	{
		r := invoke({"-r", "--from", "yaml", ".id", dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "yaml\n")
	}
	{
		r := invoke({"-r", "--from", "yaml:merge", ".id", dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "yaml\n")
	}
	{
		r := invoke({"-r", "--from", "ndjson", ".id", dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "nd1\nnd2\n")
	}

	// Mixed formats read in their own detected format without --from.
	mix_dir := make_tmp_dir(t); defer drop_tmp_dir(mix_dir)
	walk_put_file(t, mix_dir, "1.json", `{"k":1}`)
	walk_put_file(t, mix_dir, "2.yaml", "k: 2\n")
	walk_put_file(t, mix_dir, "3.toml", "k = 3\n")
	{
		r := invoke({"-c", ".k", mix_dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "1\n2\n3\n")
	}
}

@(test)
walk_files_from_file_and_stdin :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	walk_put_file(t, dir, "a.json", `{"v":1}`)
	walk_put_file(t, dir, "b.custom", `{"v":2}`)
	walk_put_file(t, dir, "#hash.json", `{"v":3}`)
	walk_put_file(t, dir, "sub/c.json", `{"v":4}`)

	pa := join_path(t, dir, "a.json"); defer delete(pa)
	pb := join_path(t, dir, "b.custom"); defer delete(pb)
	ph := join_path(t, dir, "#hash.json"); defer delete(ph)
	psub := join_path(t, dir, "sub"); defer delete(psub)

	// CRLF + blank lines + '#' filename (NOT a comment) + listed file with unknown ext + listed dir.
	list_content := strings.concatenate({"\r\n", pb, "\r\n\n", ph, "\n", psub, "\n"}); defer delete(list_content)
	walk_put_file(t, dir, "list.txt", list_content)
	plist := join_path(t, dir, "list.txt"); defer delete(plist)

	// Positional args come before --files-from entries.
	{
		r := invoke({"-c", "--files-from", plist, ".v", pa}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "1\n2\n3\n4\n")
	}

	// --files-from - reads list from stdin.
	stdin_list := strings.concatenate({pa, "\n", psub, "\n"}); defer delete(stdin_list)
	{
		r := invoke_str({"-c", "--files-from", "-", ".v"}, stdin_list); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "1\n4\n")
	}

	// NUL-delimited --files-from.
	nul_list := strings.concatenate({ph, "\x00", pa, "\x00"}); defer delete(nul_list)
	{
		r := invoke_str({"-c", "--files-from", "-", ".v"}, nul_list); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "3\n1\n")
	}

	// Empty --files-from reads nothing (does not fall back to stdin).
	walk_put_file(t, dir, "empty.list", "\n\n")
	pempty := join_path(t, dir, "empty.list"); defer delete(pempty)
	{
		r := invoke_str({"-c", "--files-from", pempty, "."}, `{"v":99}`); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "")
	}

	// --files-from - conflicts with '-' as positional arg or list entry.
	{
		r := invoke_str({"--files-from", "-", ".", "-"}, pa); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "--files-from -"), r.stderr)
	}
	{
		r := invoke_str({"--files-from", "-", "."}, "-\n"); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "--files-from -"), r.stderr)
	}

	// Missing --files-from file -> exit 2.
	missing := join_path(t, dir, "nope.list"); defer delete(missing)
	{
		r := invoke({"--files-from", missing, "."}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "Could not open file"), r.stderr)
	}

	// --files-from with -i containing '-' -> exit 2.
	walk_put_file(t, dir, "dash.list", "-\n")
	pdash := join_path(t, dir, "dash.list"); defer delete(pdash)
	{
		r := invoke({"fmt", "-i", "--files-from", pdash}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "stdin"), r.stderr)
	}
}

@(test)
walk_gitignore_rules_and_no_ignore :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. Outside a git work tree: .gitignore is NOT honoured.
	plain := make_tmp_dir(t); defer drop_tmp_dir(plain)
	walk_put_file(t, plain, ".gitignore", "skip.json\n")
	walk_put_file(t, plain, "keep.json", `{"k":"keep"}`)
	walk_put_file(t, plain, "skip.json", `{"k":"skip"}`)
	{
		r := invoke({"-r", ".k", plain}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "keep\nskip\n")
	}

	// 2. Inside a git work tree: anchored, unanchored, dir-only, nested negation, info/exclude,
	//    BOM, trailing spaces, escaped '#', case-sensitivity via .git/config.
	repo := make_tmp_dir(t); defer drop_tmp_dir(repo)
	walk_put_file(t, repo, ".git/config", "[core]\n\tignorecase = false\n")
	walk_put_file(t, repo, ".git/info/exclude", "excluded.json\n")
	// Root .gitignore with UTF-8 BOM, comment, escaped '#', trailing unescaped space,
	// anchored rule, dir-only rule, ** rule, and pattern overridden in nested dir.
	root_gi := "\xEF\xBB\xBF# comment\n\\#hash.json\n/root_only.json   \nbuild/\n**/secret.json\n*.tmp.json\n"
	walk_put_file(t, repo, ".gitignore", root_gi)

	walk_put_file(t, repo, "#hash.json", `{"k":"hash"}`)
	walk_put_file(t, repo, "root_only.json", `{"k":"root_only"}`)
	walk_put_file(t, repo, "excluded.json", `{"k":"excluded"}`)
	walk_put_file(t, repo, "keep.json", `{"k":"keep"}`)
	walk_put_file(t, repo, "CASE.json", `{"k":"case"}`)
	walk_put_file(t, repo, "a.tmp.json", `{"k":"tmp"}`)
	walk_put_file(t, repo, "build/out.json", `{"k":"build_out"}`)
	// Negation inside an ignored directory cannot unignore files in git.
	walk_put_file(t, repo, "build/.gitignore", "!out.json\n")
	walk_put_file(t, repo, "sub/root_only.json", `{"k":"sub_root_only"}`)
	walk_put_file(t, repo, "sub/secret.json", `{"k":"secret"}`)
	walk_put_file(t, repo, "sub/x.tmp.json", `{"k":"sub_tmp"}`)
	walk_put_file(t, repo, "sub/keep.tmp.json", `{"k":"sub_reinc"}`)
	walk_put_file(t, repo, "sub/.gitignore", "!keep.tmp.json\n")
	// File inside .git is skipped because .git is a VCS directory.
	walk_put_file(t, repo, ".git/inside.json", `{"k":"git_inside"}`)

	{
		r := invoke({"-r", ".k", repo}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "case\nkeep\nsub_reinc\nsub_root_only\n")
	}

	// Walking a subdirectory inherits parent .gitignore rules.
	sub_dir := join_path(t, repo, "sub"); defer delete(sub_dir)
	{
		r := invoke({"-r", ".k", sub_dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "sub_reinc\nsub_root_only\n")
	}

	// Walking an ignored directory skips it entirely.
	build_dir := join_path(t, repo, "build"); defer delete(build_dir)
	{
		r := invoke({"-r", ".k", build_dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "")
	}

	// -g does NOT override .gitignore.
	{
		r := invoke({"-r", "-g", "*.tmp.json", ".k", repo}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "sub_reinc\n")
	}

	// --no-ignore disables .gitignore and .git/info/exclude (still skips .git VCS dir).
	{
		r := invoke({"-r", "--no-ignore", "-g", "root_only.json", "-g", "excluded.json", "-g", "out.json", ".k", repo}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "build_out\nexcluded\nroot_only\nsub_root_only\n")
	}

	// Explicit named file bypasses .gitignore.
	ign_file := join_path(t, repo, "root_only.json"); defer delete(ign_file)
	{
		r := invoke({"-r", ".k", ign_file}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "root_only\n")
	}

	// 3. Linked worktree (.git file pointing at gitdir with commondir).
	wt_base := make_tmp_dir(t); defer drop_tmp_dir(wt_base)
	walk_put_file(t, wt_base, "main.git/info/exclude", "from_common.json\n")
	walk_put_file(t, wt_base, "main.git/worktrees/wt1/commondir", "../..\n")
	walk_put_file(t, wt_base, "wt1/.git", "gitdir: ../main.git/worktrees/wt1\n")
	walk_put_file(t, wt_base, "wt1/from_common.json", `{"k":"ignored"}`)
	walk_put_file(t, wt_base, "wt1/ok.json", `{"k":"ok"}`)
	wt1 := join_path(t, wt_base, "wt1"); defer delete(wt1)
	{
		r := invoke({"-r", ".k", wt1}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "ok\n")
	}
}

@(test)
walk_symlinks_vcs_and_unreadable :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	walk_put_file(t, dir, "ok.json", `{"k":"ok"}`)
	walk_put_file(t, dir, ".git/a.json", `{"k":"git"}`)
	walk_put_file(t, dir, ".hg/a.json", `{"k":"hg"}`)
	walk_put_file(t, dir, ".svn/a.json", `{"k":"svn"}`)
	walk_put_file(t, dir, ".jj/a.json", `{"k":"jj"}`)

	// VCS directories are skipped during recursive walk.
	{
		r := invoke({"-r", ".k", dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "ok\n")
	}

	// Explicitly named VCS directory IS walked.
	hg_dir := join_path(t, dir, ".hg"); defer delete(hg_dir)
	{
		r := invoke({"-r", ".k", hg_dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "hg\n")
	}

	when ODIN_OS != .Windows {
		// Symlinks inside walked dir (file symlink, dir symlink, cyclic symlink) are skipped.
		ext := make_tmp_dir(t); defer drop_tmp_dir(ext)
		walk_put_file(t, ext, "ext.json", `{"k":"ext"}`)
		ext_file := join_path(t, ext, "ext.json"); defer delete(ext_file)
		link_file := join_path(t, dir, "link_file.json"); defer delete(link_file)
		link_dir := join_path(t, dir, "link_dir"); defer delete(link_dir)
		link_loop := join_path(t, dir, "loop"); defer delete(link_loop)

		if os.symlink(ext_file, link_file) == nil &&
		   os.symlink(ext, link_dir) == nil &&
		   os.symlink(dir, link_loop) == nil {
			{
				r := invoke({"-r", ".k", dir}); defer run_out_destroy(&r)
				testing.expect_value(t, r.code, 0)
				testing.expect_value(t, r.stdout, "ok\n")
			}
			// Top-level named symlink to a directory IS followed and walked.
			{
				r := invoke({"-r", ".k", link_dir}); defer run_out_destroy(&r)
				testing.expect_value(t, r.code, 0)
				testing.expect_value(t, r.stdout, "ext\n")
			}
			// Top-level named symlink to a file IS read.
			{
				r := invoke({"-r", ".k", link_file}); defer run_out_destroy(&r)
				testing.expect_value(t, r.code, 0)
				testing.expect_value(t, r.stdout, "ext\n")
			}
		}

		// Unreadable subdirectory is reported as open error (exit 2) while siblings still run.
		if os.get_euid() != 0 {
			perm_dir := make_tmp_dir(t); defer drop_tmp_dir(perm_dir)
			walk_put_file(t, perm_dir, "a.json", `{"k":"a"}`)
			walk_put_file(t, perm_dir, "blocked/secret.json", `{"k":"secret"}`)
			walk_put_file(t, perm_dir, "z.json", `{"k":"z"}`)
			blocked := join_path(t, perm_dir, "blocked"); defer delete(blocked)
			if os.chmod(blocked, {}) == os.ERROR_NONE {
				defer _ = os.chmod(blocked, {.Read_User, .Write_User, .Execute_User})
				r := invoke({"-r", ".k", perm_dir}); defer run_out_destroy(&r)
				testing.expect_value(t, r.code, 2)
				testing.expect_value(t, r.stdout, "a\nz\n")
				testing.expect(t, strings.contains(r.stderr, "Could not open directory"), r.stderr)
			}
		}
	}
}

@(test)
walk_verbs_check_fmt_edit_schema :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. check on directory (valid, broken, gitignore skips broken file, schema check)
	cdir := make_tmp_dir(t); defer drop_tmp_dir(cdir)
	walk_put_file(t, cdir, ".git/config", "[core]\n")
	walk_put_file(t, cdir, ".gitignore", "bad.json\n")
	walk_put_file(t, cdir, "a.json", `{"n":1}`)
	walk_put_file(t, cdir, "sub/b.yaml", "n: 2\n")
	walk_put_file(t, cdir, "bad.json", `{broken`)
	{
		r := invoke({"check", cdir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "")
		testing.expect_value(t, r.stderr, "")
	}
	{
		r := invoke({"check", "--no-ignore", cdir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, "bad.json"), r.stderr)
	}
	// schema check alias over directory
	walk_put_file(t, cdir, "schema.txt", `{"type":"object","required":["n"],"properties":{"n":{"type":"integer"}}}`)
	sc_path := join_path(t, cdir, "schema.txt"); defer delete(sc_path)
	{
		r := invoke({"schema", "check", "--schema", sc_path, cdir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
	}

	// 2. fmt --check and fmt -i on directory (summaries only when len > 1, mixed formats, no guard)
	fdir := make_tmp_dir(t); defer drop_tmp_dir(fdir)
	walk_put_file(t, fdir, "a.json", `{"a":1}`)
	walk_put_file(t, fdir, "b.json", "{\n  \"b\": 2\n}\n")
	{
		r := invoke({"fmt", "--check", fdir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect_value(t, r.stdout, "")
		testing.expect(t, strings.contains(r.stderr, "stury: 1 of 2 files would change\n"), r.stderr)
	}
	// Single-file dir emits NO summary line.
	one_dir := make_tmp_dir(t); defer drop_tmp_dir(one_dir)
	walk_put_file(t, one_dir, "only.json", `{"x":1}`)
	{
		r := invoke({"fmt", "--check", one_dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, !strings.contains(r.stderr, "of 1 files"), r.stderr)
	}
	// fmt -i on directory requires --recursive (and --yes when non-interactive).
	walk_put_file(t, fdir, "c.yaml", "c:   3\n")
	{
		r := invoke({"fmt", "-i", fdir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "--recursive"), r.stderr)
	}
	{
		r := invoke({"fmt", "-i", "--recursive", fdir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "--yes"), r.stderr)
	}
	{
		r := invoke({"fmt", "-i", "--recursive", "--yes", fdir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, "stury: 2 of 3 files changed\n"), r.stderr)
	}
	{
		r := invoke({"fmt", "--check", fdir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, "stury: 0 of 3 files would change\n"), r.stderr)
	}

	// 3. edit --check, edit -i, edit --patch on directory
	edir := make_tmp_dir(t); defer drop_tmp_dir(edir)
	walk_put_file(t, edir, "1.json", "{\n  \"a\": 1\n}\n")
	walk_put_file(t, edir, "2.json", "{\n  \"a\": 2\n}\n")
	{
		r := invoke({"edit", "--check", ".a = 2", edir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "stury: 1 of 2 files would change\n"), r.stderr)
	}
	{
		r := invoke({"edit", "-i", ".a = 2", edir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
		testing.expect(t, strings.contains(r.stderr, "--recursive"), r.stderr)
	}
	{
		r := invoke({"edit", "-i", "--recursive", "--yes", ".a = 2", edir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stderr, "stury: 1 of 2 files changed\n"), r.stderr)
	}
	got1 := walk_read_file(t, edir, "1.json"); defer delete(got1)
	testing.expect(t, strings.contains(got1, `"a": 2`), got1)
	// edit --patch --check on directory prints summary
	walk_put_file(t, edir, "patch.txt", `[{"op":"replace","path":"/a","value":3}]`)
	ppath := join_path(t, edir, "patch.txt"); defer delete(ppath)
	{
		r := invoke({"edit", "--check", "--patch", ppath, edir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stderr, "stury: 2 of 2 files would change\n"), r.stderr)
	}

	// 4. schema infer on directory (mixed JSON + YAML)
	sdir := make_tmp_dir(t); defer drop_tmp_dir(sdir)
	walk_put_file(t, sdir, "a.json", `{"id":1,"name":"x"}`)
	walk_put_file(t, sdir, "b.yaml", "id: 2\nextra: true\n")
	{
		r := invoke({"schema", "infer", "-c", sdir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, `"id"`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"name"`), r.stdout)
		testing.expect(t, strings.contains(r.stdout, `"extra"`), r.stdout)
	}

	// 5. Refusal of walker flags on non-walking verbs (diff, schema sample, schema odin).
	for bad in ([][]string{
		{"diff", "-g", "*.json", "a.json", "b.json"},
		{"diff", "--no-ignore", "a.json", "b.json"},
		{"diff", "--files-from", "list.txt"},
		{"schema", "sample", "-g", "*.json", "s.json"},
		{"schema", "odin", "--no-ignore", "s.json"},
	}) {
		r := invoke(bad); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
	}

	// 6. Post-walk input family validation: --yaml-schema 1.1 works on mixed dir, refused on JSON-only dir.
	{
		r := invoke({"--yaml-schema", "1.1", "-c", ".id", sdir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "1\n2\n")
	}
	{
		r := invoke({"--yaml-schema", "1.1", "-c", ".", one_dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
	}
}

@(test)
walk_each_exit_status_hint_and_parallel :: proc(t: ^testing.T) {
	testkit.deadline(t)
	dir := make_tmp_dir(t); defer drop_tmp_dir(dir)

	walk_put_file(t, dir, "1.json", `{"ok":false,"v":1}`)
	walk_put_file(t, dir, "2.json", `{"ok":true,"v":2}`)
	walk_put_file(t, dir, "3.json", `{"ok":true,"v":3}`)

	// --each + -e exits non-zero if ANY file produces falsy output (even if last file is truthy).
	{
		r := invoke({"--each", "-e", ".ok", dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, strings.contains(r.stdout, "1.json:false\n"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "2.json:true\n"), r.stdout)
		testing.expect(t, strings.contains(r.stdout, "3.json:true\n"), r.stdout)
	}

	// --each on a walked directory with 1 file still shows FILE: label; --no-filename hides it.
	one_dir := make_tmp_dir(t); defer drop_tmp_dir(one_dir)
	walk_put_file(t, one_dir, "solo.json", `{"v":7}`)
	{
		r := invoke({"--each", ".v", one_dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, strings.contains(r.stdout, "solo.json:7\n"), r.stdout)
	}
	{
		r := invoke({"--each", "--no-filename", ".v", one_dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "7\n")
	}

	// Hint on stderr ONLY when plain filter run with a directory arg and no --each fails.
	HINT :: "stury: hint: --each runs each file on its own\n"
	bad_dir := make_tmp_dir(t); defer drop_tmp_dir(bad_dir)
	walk_put_file(t, bad_dir, "a.json", `{"v":1}`)
	walk_put_file(t, bad_dir, "b.json", `{broken`)
	// Failing plain run on dir -> hint on stderr, never stdout.
	{
		r := invoke({".v", bad_dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, strings.contains(r.stderr, HINT), r.stderr)
		testing.expect(t, !strings.contains(r.stdout, HINT), r.stdout)
	}
	// Failing plain run on dir WITH --each -> NO hint.
	{
		r := invoke({"--each", ".v", bad_dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, !strings.contains(r.stderr, HINT), r.stderr)
	}
	// Succeeding plain run on dir -> NO hint.
	{
		r := invoke({".v", dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect(t, !strings.contains(r.stderr, HINT), r.stderr)
	}
	// -e falsy (exit 1) on dir -> NO hint.
	{
		r := invoke({"-e", "false", one_dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 1)
		testing.expect(t, !strings.contains(r.stderr, HINT), r.stderr)
	}
	// Compile error (exit 3) on dir -> NO hint.
	{
		r := invoke({"[", one_dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 3)
		testing.expect(t, !strings.contains(r.stderr, HINT), r.stderr)
	}
	// Named file without dir failing -> NO hint.
	bad_file := join_path(t, bad_dir, "b.json"); defer delete(bad_file)
	{
		r := invoke({".v", bad_file}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, !strings.contains(r.stderr, HINT), r.stderr)
	}
	// Subcommand (check) failing on dir -> NO hint.
	{
		r := invoke({"check", bad_dir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 5)
		testing.expect(t, !strings.contains(r.stderr, HINT), r.stderr)
	}

	// Parallel multi-file run on walked directory: --threads 1 vs --threads 4 match exactly.
	pdir := make_tmp_dir(t); defer drop_tmp_dir(pdir)
	walk_put_file(t, pdir, "01.json", `{"v":1}`)
	walk_put_file(t, pdir, "02.json", `{"v":2}`)
	walk_put_file(t, pdir, "03.json", `{"v":3}`)
	walk_put_file(t, pdir, "04.json", `{"v":4}`)
	r1 := invoke({"--threads", "1", "-c", ".v", pdir}); defer run_out_destroy(&r1)
	r4 := invoke({"--threads", "4", "-c", ".v", pdir}); defer run_out_destroy(&r4)
	testing.expect_value(t, r1.code, 0)
	testing.expect_value(t, r4.code, 0)
	testing.expect_value(t, r1.stdout, "1\n2\n3\n4\n")
	testing.expect_value(t, r4.stdout, r1.stdout)

	// Direct walk_paths API returns clean Walk_Result with zero leaks on destroy.
	wr := cli.walk_paths({pdir}, nil, false, engine.Spec{}, .Single, true, context.allocator)
	defer cli.walk_result_destroy(&wr)
	testing.expect(t, wr.walked && wr.walked_dir)
	testing.expect_value(t, len(wr.files), 4)
	testing.expect_value(t, filepath.base(wr.files[0]), "01.json")
	testing.expect_value(t, filepath.base(wr.files[3]), "04.json")
}

@(test)
walk_seq_in_place_gz_jsonc_dir_glob_and_depth_cap :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `--seq dir/` filters to JSON/JSON-seq files (does not parse `.yaml`/`.toml`/`.csv` as JSON-seq).
	sdir := make_tmp_dir(t); defer drop_tmp_dir(sdir)
	walk_put_file(t, sdir, "a.jsonseq", "\x1e{\"v\":1}\n\x1e{\"v\":2}\n")
	walk_put_file(t, sdir, "b.json", "\x1e{\"v\":3}\n")
	walk_put_file(t, sdir, "skip.yaml", "v: 4\n")
	walk_put_file(t, sdir, "skip.toml", "v = 5\n")
	walk_put_file(t, sdir, "skip.csv", "v\n6\n")
	{
		r := invoke({"--seq", "-c", ".v", sdir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stderr, "")
		testing.expect_value(t, r.stdout, "\x1e1\n\x1e2\n\x1e3\n")
	}

	// 2. `fmt -i dir/` and `edit -i dir/` skip `.gz` files by default (while explicit `-g '*.gz'` still selects them).
	gdir := make_tmp_dir(t); defer drop_tmp_dir(gdir)
	walk_put_file(t, gdir, "a.json", `{"a":1}`)
	walk_put_file(t, gdir, "archive.json.gz", "not-even-valid-gzip")
	{
		r := invoke({"fmt", "-i", "--recursive", "--yes", gdir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		got := walk_read_file(t, gdir, "a.json"); defer delete(got)
		testing.expect_value(t, got, "{\n  \"a\": 1\n}\n")
	}
	{
		r := invoke({"edit", "-i", "--recursive", "--yes", ".a = 2", gdir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		got := walk_read_file(t, gdir, "a.json"); defer delete(got)
		testing.expect(t, strings.contains(got, `"a": 2`), got)
	}
	{
		r := invoke({"fmt", "-i", "--recursive", "--yes", "-g", "*.gz", gdir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 2)
	}

	// 3. `--from jsonc dir/` and `--from json5 dir/` include `.json` files (e.g. `tsconfig.json`).
	jcdir := make_tmp_dir(t); defer drop_tmp_dir(jcdir)
	walk_put_file(t, jcdir, "tsconfig.json", "{\n  // comment\n  \"v\": 1,\n}\n")
	walk_put_file(t, jcdir, "extra.jsonc", "{ /* c */ \"v\": 2 }\n")
	walk_put_file(t, jcdir, "five.json5", "{ v: 3, }\n")
	walk_put_file(t, jcdir, "other.yaml", "v: 9\n")
	{
		r := invoke({"--from", "jsonc", "-c", ".v", jcdir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "2\n1\n")
	}
	{
		r := invoke({"--from", "json5", "-c", ".v", jcdir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "3\n1\n")
	}

	// 4. Positive directory-only glob `-g 'configs/'` matches files inside `configs/` (respecting exclusions & anchoring).
	ddir := make_tmp_dir(t); defer drop_tmp_dir(ddir)
	walk_put_file(t, ddir, "root.json", `{"k":"root"}`)
	walk_put_file(t, ddir, "configs/a.json", `{"k":"cfg_a"}`)
	walk_put_file(t, ddir, "configs/sub/b.yaml", "k: cfg_b\n")
	walk_put_file(t, ddir, "configs/README.txt", "ignore me")
	walk_put_file(t, ddir, "nested/configs/c.json", `{"k":"nested_c"}`)
	{
		r := invoke({"-r", "-g", "configs/", ".k", ddir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "cfg_a\ncfg_b\nnested_c\n")
	}
	{
		r := invoke({"-r", "-g", "/configs/", ".k", ddir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "cfg_a\ncfg_b\n")
	}
	{
		r := invoke({"-r", "-g", "configs/", "-g", "!*.yaml", ".k", ddir}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "cfg_a\nnested_c\n")
	}

	// 5. Recursion depth cap (`MAX_WALK_DEPTH`) stops cleanly without overflowing stack.
	deep := make_tmp_dir(t); defer drop_tmp_dir(deep)
	walk_put_file(t, deep, "d/top.json", `{"k":"top"}`)
	sb := strings.builder_make(); defer strings.builder_destroy(&sb)
	for i in 0 ..< cli.MAX_WALK_DEPTH + 4 {
		if i > 0 { strings.write_byte(&sb, '/') }
		strings.write_byte(&sb, 'd')
	}
	strings.write_string(&sb, "/too_deep.json")
	walk_put_file(t, deep, strings.to_string(sb), `{"k":"deep"}`)
	{
		r := invoke({"-r", ".k", deep}); defer run_out_destroy(&r)
		testing.expect_value(t, r.code, 0)
		testing.expect_value(t, r.stdout, "top\n")
	}
}

@(test)
walk_recursive_yes_validation_and_ignore_files :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// 1. `--recursive` requires `--in-place`; `--yes` requires `--in-place --recursive`.
	{
		r1 := invoke_str({"fmt", "--recursive"}, `{"a":1}`); defer run_out_destroy(&r1)
		testing.expect_value(t, r1.code, 2)
		testing.expect(t, strings.contains(r1.stderr, "--recursive requires --in-place"), r1.stderr)

		r2 := invoke_str({"edit", "--recursive", "."}, `{"a":1}`); defer run_out_destroy(&r2)
		testing.expect_value(t, r2.code, 2)
		testing.expect(t, strings.contains(r2.stderr, "--recursive requires --in-place"), r2.stderr)

		r3 := invoke_str({"fmt", "--yes"}, `{"a":1}`); defer run_out_destroy(&r3)
		testing.expect_value(t, r3.code, 2)
		testing.expect(t, strings.contains(r3.stderr, "--yes requires --in-place --recursive"), r3.stderr)

		r4 := invoke_str({"fmt", "-i", "--yes", "x.json"}, `{"a":1}`); defer run_out_destroy(&r4)
		testing.expect_value(t, r4.code, 2)
		testing.expect(t, strings.contains(r4.stderr, "--yes requires --in-place --recursive"), r4.stderr)
	}

	// 2. `.ignore` and `.sturyignore` inside a git repo follow `.gitignore` < `.ignore` < `.sturyignore` precedence.
	{
		gdir := make_tmp_dir(t); defer drop_tmp_dir(gdir)
		walk_put_file(t, gdir, ".git/HEAD", "ref: refs/heads/main\n")
		walk_put_file(t, gdir, ".gitignore", "a.json\nb.json\nc.json\n")
		walk_put_file(t, gdir, ".ignore", "!b.json\n!c.json\nd.json\n")
		walk_put_file(t, gdir, ".sturyignore", "c.json\n!d.json\ne.json\n")
		walk_put_file(t, gdir, "a.json", `{"k":"a"}`)
		walk_put_file(t, gdir, "b.json", `{"k":"b"}`)
		walk_put_file(t, gdir, "c.json", `{"k":"c"}`)
		walk_put_file(t, gdir, "d.json", `{"k":"d"}`)
		walk_put_file(t, gdir, "e.json", `{"k":"e"}`)
		walk_put_file(t, gdir, "keep.json", `{"k":"keep"}`)

		r := invoke({"-r", ".k", gdir}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "git ignore precedence failed: %s", r.stderr)
		testing.expect_value(t, r.stdout, "b\nd\nkeep\n")

		r_no := invoke({"-r", "--no-ignore", ".k", gdir}); defer run_out_destroy(&r_no)
		testing.expect_value(t, r_no.code, 0)
		testing.expect_value(t, r_no.stdout, "a\nb\nc\nd\ne\nkeep\n")
	}

	// 3. Outside a git repo, `.ignore` and `.sturyignore` still apply (while `.gitignore` does not), and `--no-ignore` disables them.
	{
		ndir := make_tmp_dir(t); defer drop_tmp_dir(ndir)
		walk_put_file(t, ndir, ".gitignore", "gi_only.json\n")
		walk_put_file(t, ndir, ".ignore", "ig_drop.json\noverride.json\n")
		walk_put_file(t, ndir, ".sturyignore", "!override.json\nsi_drop.json\n")
		walk_put_file(t, ndir, "gi_only.json", `{"k":"gi"}`)
		walk_put_file(t, ndir, "ig_drop.json", `{"k":"ig"}`)
		walk_put_file(t, ndir, "override.json", `{"k":"ov"}`)
		walk_put_file(t, ndir, "si_drop.json", `{"k":"si"}`)
		walk_put_file(t, ndir, "sub/.ignore", "nested_drop.json\n")
		walk_put_file(t, ndir, "sub/nested_drop.json", `{"k":"nd"}`)
		walk_put_file(t, ndir, "sub/ok.json", `{"k":"ok"}`)

		r := invoke({"-r", ".k", ndir}); defer run_out_destroy(&r)
		testing.expectf(t, r.code == 0, "non-git ignore failed: %s", r.stderr)
		testing.expect_value(t, r.stdout, "gi\nov\nok\n")

		r_no := invoke({"-r", "--no-ignore", ".k", ndir}); defer run_out_destroy(&r_no)
		testing.expect_value(t, r_no.code, 0)
		testing.expect_value(t, r_no.stdout, "gi\nig\nov\nsi\nnd\nok\n")
	}
}
