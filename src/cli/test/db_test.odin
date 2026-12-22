package cli_tests

import "core:os"
import "core:strings"
import "core:testing"
import "stury:testkit"

@(test)
cli_db_full_crud_edit_and_help :: proc(t: ^testing.T) {
	testkit.deadline(t)

	tmp := make_tmp_dir(t)
	defer drop_tmp_dir(tmp)

	store := join_path(t, tmp, "app.stdb")
	defer delete(store)

	// 1. Help & usage.
	h := invoke({"help", "db"})
	defer run_out_destroy(&h)
	testing.expect_value(t, h.code, 0)
	testing.expect(t, strings.contains(h.stdout, "Usage: stury db <action>"))
	testing.expect(t, strings.contains(h.stdout, "--keep-raw"))

	// 2. Init.
	r_init := invoke({"db", "init", store})
	defer run_out_destroy(&r_init)
	testing.expectf(t, r_init.code == 0, "db init failed: %s", r_init.stderr)

	// 3. Put from file (JSONC with comments) and from stdin (-).
	cfg_path := join_path(t, tmp, "auth.jsonc")
	defer delete(cfg_path)
	jsonc_src := "// auth service\n{\n  \"port\": 8080\n}\n"
	testing.expect(t, os.write_entire_file(cfg_path, transmute([]u8)jsonc_src) == nil)

	r_put1 := invoke({"db", "put", store, "services/auth.jsonc", cfg_path, "--tag", "prod", "--keep-raw"})
	defer run_out_destroy(&r_put1)
	testing.expectf(t, r_put1.code == 0, "db put file failed: %s", r_put1.stderr)

	csv_stdin := "id,name\n1,ada\n2,bob\n"
	r_put2 := invoke_str({"db", "put", store, "data/users.csv", "-", "--from", "csv", "--infer", "--no-keep-raw"}, csv_stdin)
	defer run_out_destroy(&r_put2)
	testing.expectf(t, r_put2.code == 0, "db put stdin failed: %s", r_put2.stderr)

	// 4. Get verbatim + --to json + -o output file.
	r_get1 := invoke({"db", "get", store, "auth"})
	defer run_out_destroy(&r_get1)
	testing.expect_value(t, r_get1.code, 0)
	testing.expect_value(t, r_get1.stdout, jsonc_src)

	out_file := join_path(t, tmp, "users.json")
	defer delete(out_file)
	r_get2 := invoke({"db", "get", store, "users", "--to", "json", "-o", out_file})
	defer run_out_destroy(&r_get2)
	testing.expectf(t, r_get2.code == 0, "db get -o failed: %s", r_get2.stderr)
	written, werr := os.read_entire_file_from_path(out_file, context.allocator)
	testing.expect(t, werr == nil)
	defer delete(written)
	testing.expect(t, strings.contains(string(written), `"ada"`))

	// 5. Edit with jq and --sq (preserves comment in JSONC!).
	r_ed1 := invoke({"db", "edit", store, "auth", `.port = 9090`})
	defer run_out_destroy(&r_ed1)
	testing.expectf(t, r_ed1.code == 0, "db edit jq failed: %s", r_ed1.stderr)

	r_ed2 := invoke({"db", "edit", store, "auth", "--sq", `update { set input.port = 9443 }`})
	defer run_out_destroy(&r_ed2)
	testing.expectf(t, r_ed2.code == 0, "db edit sq failed: %s", r_ed2.stderr)

	r_get3 := invoke({"db", "get", store, "auth"})
	defer run_out_destroy(&r_get3)
	testing.expect_value(t, r_get3.code, 0)
	testing.expect(t, strings.contains(r_get3.stdout, "// auth service"))
	testing.expect(t, strings.contains(r_get3.stdout, `"port": 9443`))

	// 6. Ls (JSON & --to table + --prefix / -g) and stat (store & file).
	r_ls := invoke({"db", "ls", store, "--prefix", "services/"})
	defer run_out_destroy(&r_ls)
	testing.expect_value(t, r_ls.code, 0)
	testing.expect(t, strings.contains(r_ls.stdout, `"services/auth.jsonc"`))
	testing.expect(t, !strings.contains(r_ls.stdout, `"data/users.csv"`))

	r_ls_tbl := invoke({"db", "ls", store, "--to", "table"})
	defer run_out_destroy(&r_ls_tbl)
	testing.expect_value(t, r_ls_tbl.code, 0)
	testing.expect(t, strings.contains(r_ls_tbl.stdout, "services/auth.jsonc"))

	r_stat_all := invoke({"db", "stat", store})
	defer run_out_destroy(&r_stat_all)
	testing.expect_value(t, r_stat_all.code, 0)
	testing.expect(t, strings.contains(r_stat_all.stdout, `"files": 2`))

	r_stat_one := invoke({"db", "stat", store, "users"})
	defer run_out_destroy(&r_stat_one)
	testing.expect_value(t, r_stat_one.code, 0)
	testing.expect(t, strings.contains(r_stat_one.stdout, `"mode": "tabular"`))

	// 7. Mv, Rm, Compact.
	r_mv := invoke({"db", "mv", store, "auth", "services/gateway.jsonc", "--alias", "gw"})
	defer run_out_destroy(&r_mv)
	testing.expect_value(t, r_mv.code, 0)

	r_rm := invoke({"db", "rm", store, "users"})
	defer run_out_destroy(&r_rm)
	testing.expect_value(t, r_rm.code, 0)

	r_cmp := invoke({"db", "compact", store})
	defer run_out_destroy(&r_cmp)
	testing.expect_value(t, r_cmp.code, 0)
	testing.expect(t, strings.contains(r_cmp.stdout, `"blobs_removed"`))

	// 8. Regression checks:
	//    - Glob basename matching (`*.jsonc`), last-match-wins `!` negation, and `-c` compact output.
	r_ls_g1 := invoke({"db", "ls", store, "-g", "*.jsonc", "-c"})
	defer run_out_destroy(&r_ls_g1)
	testing.expectf(t, r_ls_g1.code == 0, "db ls -g -c failed: %s", r_ls_g1.stderr)
	testing.expect(t, strings.contains(r_ls_g1.stdout, `"services/gateway.jsonc"`))
	testing.expect(t, !strings.contains(r_ls_g1.stdout, "\n  "))

	r_ls_g2 := invoke({"db", "ls", store, "-g", "!services/*", "-g", "services/gateway.jsonc"})
	defer run_out_destroy(&r_ls_g2)
	testing.expect_value(t, r_ls_g2.code, 0)
	testing.expect(t, strings.contains(r_ls_g2.stdout, `"services/gateway.jsonc"`))

	//    - `-o` rejected on init/put/edit/rm/mv; `-o <store>` rejected; binary `db get` on TTY refused.
	r_bad_o := invoke({"db", "rm", store, "gw", "-o", out_file})
	defer run_out_destroy(&r_bad_o)
	testing.expect_value(t, r_bad_o.code, 2)

	r_bad_o_store := invoke({"db", "get", store, "gw", "-o", store})
	defer run_out_destroy(&r_bad_o_store)
	testing.expect_value(t, r_bad_o_store.code, 2)

	cbor_bytes := [4]u8{0xa1, 0x61, 'a', 0x01} // {"a": 1}
	r_put_bin := invoke({"db", "put", store, "bin.cbor", "-", "--from", "cbor"}, stdin_bytes = cbor_bytes[:])
	defer run_out_destroy(&r_put_bin)
	testing.expectf(t, r_put_bin.code == 0, "db put cbor failed: %s", r_put_bin.stderr)

	r_tty_bin := invoke({"db", "get", store, "bin.cbor"}, stdout_tty = true)
	defer run_out_destroy(&r_tty_bin)
	testing.expect_value(t, r_tty_bin.code, 2)
	testing.expect(t, strings.contains(r_tty_bin.stderr, "refusing to write binary"))

	r_pipe_bin := invoke({"db", "get", store, "bin.cbor"}, stdout_tty = false)
	defer run_out_destroy(&r_pipe_bin)
	testing.expect_value(t, r_pipe_bin.code, 0)

	r_get_nl := invoke({"db", "get", store, "gw", "--to", "json"})
	defer run_out_destroy(&r_get_nl)
	testing.expect_value(t, r_get_nl.code, 0)
	testing.expect(t, len(r_get_nl.stdout) > 0 && r_get_nl.stdout[len(r_get_nl.stdout) - 1] == '\n')

	//    - Compile error on `db edit` exits EXIT_COMPILE (3); missing input file exits EXIT_USAGE (2).
	r_comp_err := invoke({"db", "edit", store, "gw", `.port = (`})
	defer run_out_destroy(&r_comp_err)
	testing.expect_value(t, r_comp_err.code, 3)

	nope_path := join_path(t, tmp, "nope.json")
	defer delete(nope_path)
	r_missing_in := invoke({"db", "put", store, "x.json", nope_path})
	defer run_out_destroy(&r_missing_in)
	testing.expect_value(t, r_missing_in.code, 2)

	//    - Error cases: path traversal, conflicting keep-raw flags, --prefix on non-ls.
	r_bad1 := invoke_str({"db", "put", store, "../evil.json", "-"}, `{}`)
	defer run_out_destroy(&r_bad1)
	testing.expect(t, r_bad1.code != 0)

	r_bad2 := invoke_str({"db", "put", store, "a.json", "-", "--keep-raw", "--no-keep-raw"}, `{}`)
	defer run_out_destroy(&r_bad2)
	testing.expect_value(t, r_bad2.code, 2)

	r_bad3 := invoke({"db", "stat", store, "--prefix", ""})
	defer run_out_destroy(&r_bad3)
	testing.expect_value(t, r_bad3.code, 2)

	//    - Shell completions include `db` actions across bash, zsh, and fish.
	for sh in ([3]string{"bash", "zsh", "fish"}) {
		rc := invoke({"completions", sh})
		defer run_out_destroy(&rc)
		testing.expect_value(t, rc.code, 0)
		for act in ([?]string{"init", "put", "get", "edit", "rm", "mv", "ls", "stat", "compact", "sync", "export", "index", "query"}) {
			testing.expectf(t, strings.contains(rc.stdout, act), "completions %s missing db action %q", sh, act)
		}
	}
}

@(test)
cli_db_sync_export_index_and_query :: proc(t: ^testing.T) {
	testkit.deadline(t)

	tmp := make_tmp_dir(t)
	defer drop_tmp_dir(tmp)

	store := join_path(t, tmp, "catalog.stdb")
	defer delete(store)
	src_dir := join_path(t, tmp, "src")
	defer delete(src_dir)
	out_dir := join_path(t, tmp, "exported")
	defer delete(out_dir)

	testing.expect(t, os.make_directory_all(src_dir) == nil)
	svc_dir := join_path(t, src_dir, "services")
	defer delete(svc_dir)
	testing.expect(t, os.make_directory_all(svc_dir) == nil)

	// Help for `db index`.
	hi := invoke({"help", "db", "index"})
	defer run_out_destroy(&hi)
	testing.expect_value(t, hi.code, 0)
	testing.expect(t, strings.contains(hi.stdout, "stury db index add"))
	testing.expect(t, strings.contains(hi.stdout, "--unique"))

	// Init store.
	ri := invoke({"db", "init", store})
	defer run_out_destroy(&ri)
	testing.expectf(t, ri.code == 0, "db init failed: %s", ri.stderr)

	// Populate source directory with YAML, CSV, NDJSON, plus a `.gitignore`d file.
	users_p := join_path(t, src_dir, "users.csv")
	defer delete(users_p)
	events_p := join_path(t, src_dir, "events.ndjson")
	defer delete(events_p)
	auth_p := join_path(t, svc_dir, "auth.yaml")
	defer delete(auth_p)
	ign_p := join_path(t, src_dir, ".sturyignore")
	defer delete(ign_p)
	secret_p := join_path(t, src_dir, "secret.json")
	defer delete(secret_p)

	testing.expect(t, os.write_entire_file(users_p, transmute([]u8)string("id,name\n1,ada\n2,bob\n3,carol\n")) == nil)
	testing.expect(t, os.write_entire_file(events_p, transmute([]u8)string("{\"eid\":10,\"user_id\":1,\"kind\":\"login\"}\n{\"eid\":11,\"user_id\":3,\"kind\":\"buy\"}\n")) == nil)
	testing.expect(t, os.write_entire_file(auth_p, transmute([]u8)string("# auth svc\nname: auth\nport: 8080\n")) == nil)
	testing.expect(t, os.write_entire_file(ign_p, transmute([]u8)string("secret.json\n")) == nil)
	testing.expect(t, os.write_entire_file(secret_p, transmute([]u8)string("{\"token\":\"hide\"}\n")) == nil)

	// 1. Sync directory (honors .sturyignore -> 3 files added, secret.json ignored).
	rs1 := invoke({"db", "sync", store, src_dir, "--infer"})
	defer run_out_destroy(&rs1)
	testing.expectf(t, rs1.code == 0, "db sync failed: %s", rs1.stderr)
	testing.expect(t, strings.contains(rs1.stdout, `"added": 3`))

	// Re-sync unchanged -> 3 unchanged.
	rs2 := invoke({"db", "sync", store, src_dir, "--infer"})
	defer run_out_destroy(&rs2)
	testing.expect_value(t, rs2.code, 0)
	testing.expect(t, strings.contains(rs2.stdout, `"unchanged": 3`))

	// Edit auth locally -> sync with modified auth refuses conflict unless --force.
	re := invoke({"db", "edit", store, "auth", `.port = 9090`})
	defer run_out_destroy(&re)
	testing.expectf(t, re.code == 0, "db edit failed: %s", re.stderr)

	testing.expect(t, os.write_entire_file(auth_p, transmute([]u8)string("# auth svc\nname: auth\nport: 7070\n")) == nil)
	rs_conf := invoke({"db", "sync", store, src_dir, "--infer"})
	defer run_out_destroy(&rs_conf)
	testing.expect(t, rs_conf.code != 0, "expected conflict refusal without --force")

	rs_force := invoke({"db", "sync", store, src_dir, "--infer", "--force"})
	defer run_out_destroy(&rs_force)
	testing.expectf(t, rs_force.code == 0, "db sync --force failed: %s", rs_force.stderr)
	testing.expect(t, strings.contains(rs_force.stdout, `"updated": 1`))

	// 2. Index add, ls, query (--sql, --sq, jq), and rm.
	rix_add := invoke({"db", "index", "add", store, "idx_users_id", "--file", "users", "--path", "id", "--unique"})
	defer run_out_destroy(&rix_add)
	testing.expectf(t, rix_add.code == 0, "db index add failed: %s", rix_add.stderr)

	rix_ls := invoke({"db", "index", "ls", store, "--to", "table"})
	defer run_out_destroy(&rix_ls)
	testing.expectf(t, rix_ls.code == 0, "db index ls failed: %s", rix_ls.stderr)
	testing.expect(t, strings.contains(rix_ls.stdout, "idx_users_id"))
	testing.expect(t, strings.contains(rix_ls.stdout, "users.csv"))

	// SQL cross-file indexed join + virtual `_files`.
	rq_sql := invoke({"db", "query", store, "--sql", `SELECT e.eid, u.name, e.kind FROM events e JOIN users u ON e.user_id = u.id ORDER BY e.eid`, "-c"})
	defer run_out_destroy(&rq_sql)
	testing.expectf(t, rq_sql.code == 0, "db query --sql failed: %s", rq_sql.stderr)
	testing.expect(t, strings.contains(rq_sql.stdout, `"ada"`))
	testing.expect(t, strings.contains(rq_sql.stdout, `"carol"`))
	testing.expect(t, !strings.contains(rq_sql.stdout, `"bob"`))

	rq_files := invoke({"db", "query", store, "--sql", `SELECT path, alias FROM _files ORDER BY path`, "--to", "table"})
	defer run_out_destroy(&rq_files)
	testing.expectf(t, rq_files.code == 0, "db query --sql _files failed: %s", rq_files.stderr)
	testing.expect(t, strings.contains(rq_files.stdout, "services/auth.yaml"))

	// sq cross-file indexed join.
	rq_sq := invoke({"db", "query", store, "--sq", `for e in sources.events { join u in sources.users on e.user_id == u.id; order by e.eid; yield { eid: e.eid, name: u.name } }`, "-c"})
	defer run_out_destroy(&rq_sq)
	testing.expectf(t, rq_sq.code == 0, "db query --sq failed: %s", rq_sq.stderr)
	testing.expect(t, strings.contains(rq_sq.stdout, `"ada"`))
	testing.expect(t, strings.contains(rq_sq.stdout, `"carol"`))

	// jq query with --file and -r, plus -g streaming with `input_filename`.
	rq_jq1 := invoke({"db", "query", store, "--file", "auth", "-r", `.name`})
	defer run_out_destroy(&rq_jq1)
	testing.expectf(t, rq_jq1.code == 0, "db query jq --file failed: %s", rq_jq1.stderr)
	testing.expect_value(t, rq_jq1.stdout, "auth\n")

	rq_jq2 := invoke({"db", "query", store, "-g", "services/*.yaml", "-c", `{file: input_filename, port: .port}`})
	defer run_out_destroy(&rq_jq2)
	testing.expectf(t, rq_jq2.code == 0, "db query jq -g failed: %s", rq_jq2.stderr)
	testing.expect(t, strings.contains(rq_jq2.stdout, `"services/auth.yaml"`))
	testing.expect(t, strings.contains(rq_jq2.stdout, `7070`))

	rix_rm := invoke({"db", "index", "rm", store, "idx_users_id"})
	defer run_out_destroy(&rix_rm)
	testing.expectf(t, rix_rm.code == 0, "db index rm failed: %s", rix_rm.stderr)

	// 3. Export & export --changed.
	rex1 := invoke({"db", "export", store, out_dir})
	defer run_out_destroy(&rex1)
	testing.expectf(t, rex1.code == 0, "db export failed: %s", rex1.stderr)
	testing.expect(t, strings.contains(rex1.stdout, `"exported": 3`))

	exp_auth := join_path(t, out_dir, "services/auth.yaml")
	defer delete(exp_auth)
	auth_bytes, aerr := os.read_entire_file_from_path(exp_auth, context.allocator)
	testing.expect(t, aerr == nil)
	defer delete(auth_bytes)
	testing.expect(t, strings.contains(string(auth_bytes), "# auth svc"))

	rex2 := invoke({"db", "export", store, out_dir, "--changed"})
	defer run_out_destroy(&rex2)
	testing.expect_value(t, rex2.code, 0)
	testing.expect(t, strings.contains(rex2.stdout, `"exported": 0`))
	testing.expect(t, strings.contains(rex2.stdout, `"skipped": 3`))

	// 4. Binary `--to cbor`, canonical `--to json:jcs`, `--to json-seq`, and flag validation guards.
	r_ls_cbor := invoke({"db", "ls", store, "--to", "cbor"})
	defer run_out_destroy(&r_ls_cbor)
	testing.expectf(t, r_ls_cbor.code == 0, "db ls --to cbor failed: %s", r_ls_cbor.stderr)
	testing.expect(t, len(r_ls_cbor.stdout) > 0 && r_ls_cbor.stdout[len(r_ls_cbor.stdout) - 1] != '\n', "binary CBOR output must not have trailing newline")

	r_q_jcs := invoke({"db", "query", store, "--file", "auth", "--to", "json:jcs", `.`})
	defer run_out_destroy(&r_q_jcs)
	testing.expectf(t, r_q_jcs.code == 0, "db query --to json:jcs failed: %s", r_q_jcs.stderr)
	testing.expect(t, len(r_q_jcs.stdout) > 0 && r_q_jcs.stdout[len(r_q_jcs.stdout) - 1] != '\n', "JCS output must not have trailing newline")
	testing.expect_value(t, r_q_jcs.stdout, `{"name":"auth","port":7070}`)

	r_q_seq := invoke({"db", "query", store, "--file", "auth", "--to", "json-seq", `.port`})
	defer run_out_destroy(&r_q_seq)
	testing.expectf(t, r_q_seq.code == 0, "db query --to json-seq failed: %s", r_q_seq.stderr)
	testing.expect(t, len(r_q_seq.stdout) >= 2 && r_q_seq.stdout[0] == 0x1e, "json-seq output must start with RS (0x1e)")

	// `-o` inside store dir must be rejected; `--no-config` accepted.
	inside_store_out := join_path(t, store, "blobs/leak.json")
	defer delete(inside_store_out)
	r_bad_inside := invoke({"db", "ls", store, "-o", inside_store_out})
	defer run_out_destroy(&r_bad_inside)
	testing.expect_value(t, r_bad_inside.code, 2)

	r_nocfg := invoke({"db", "ls", store, "--no-config"})
	defer run_out_destroy(&r_nocfg)
	testing.expect_value(t, r_nocfg.code, 0)

	// Symlink escape guard in `db export`: plant a symlink inside a fresh export dir pointing outside.
	when ODIN_OS != .Windows {
		sym_export := join_path(t, tmp, "sym_export")
		defer delete(sym_export)
		outside_dir := join_path(t, tmp, "outside")
		defer delete(outside_dir)
		testing.expect(t, os.make_directory_all(sym_export) == nil)
		testing.expect(t, os.make_directory_all(outside_dir) == nil)
		sym_svc := join_path(t, sym_export, "services")
		defer delete(sym_svc)
		testing.expect(t, os.symlink(outside_dir, sym_svc) == nil)

		r_sym := invoke({"db", "export", store, sym_export})
		defer run_out_destroy(&r_sym)
		testing.expect(t, r_sym.code != 0, "db export must reject symlink traversal")
		escaped_file := join_path(t, outside_dir, "auth.yaml")
		defer delete(escaped_file)
		testing.expect(t, !os.exists(escaped_file), "db export must not write outside export root via symlink")
	}

	// Glob-scoped `db sync -g '*.yaml' --delete`: removing a .yaml file deletes only matching .yaml entries, leaving .csv intact.
	{
		tmp_yaml := join_path(t, src_dir, "services/temp.yaml")
		defer delete(tmp_yaml)
		testing.expect(t, os.write_entire_file_from_string(tmp_yaml, "tmp: true\n") == nil)
		r_sy_add := invoke({"db", "sync", store, src_dir, "-g", "*.yaml"})
		defer run_out_destroy(&r_sy_add)
		testing.expect_value(t, r_sy_add.code, 0)
		_ = os.remove(tmp_yaml)
		r_sy_del := invoke({"db", "sync", store, src_dir, "-g", "*.yaml", "--delete"})
		defer run_out_destroy(&r_sy_del)
		testing.expect_value(t, r_sy_del.code, 0)
		testing.expect(t, strings.contains(r_sy_del.stdout, `"deleted": 1`))
		r_ls_keep := invoke({"db", "ls", store})
		defer run_out_destroy(&r_ls_keep)
		testing.expect_value(t, r_ls_keep.code, 0)
		testing.expect(t, strings.contains(r_ls_keep.stdout, `"users.csv"`))
		testing.expect(t, !strings.contains(r_ls_keep.stdout, `"services/temp.yaml"`))
	}

	// Flag validation guards.
	r_bad_sql_sq := invoke({"db", "query", store, "--sql", "--sq", "SELECT 1"})
	defer run_out_destroy(&r_bad_sql_sq)
	testing.expect_value(t, r_bad_sql_sq.code, 2)

	r_bad_file_sql := invoke({"db", "query", store, "--sql", "--file", "auth", "SELECT 1"})
	defer run_out_destroy(&r_bad_file_sql)
	testing.expect_value(t, r_bad_file_sql.code, 2)

	r_bad_mw := invoke({"db", "ls", store, "--max-width", "80"})
	defer run_out_destroy(&r_bad_mw)
	testing.expect_value(t, r_bad_mw.code, 2)

	r_bad_raw_tbl := invoke({"db", "query", store, "--file", "auth", "-r", "--to", "table", `.`})
	defer run_out_destroy(&r_bad_raw_tbl)
	testing.expect_value(t, r_bad_raw_tbl.code, 2)

	// `db query --to csv` and `--to cbor` emit actual CSV and valid CBOR (not NDJSON/JSON).
	r_q_csv := invoke({"db", "query", store, "--sql", "SELECT id, name FROM users ORDER BY id", "--to", "csv"})
	defer run_out_destroy(&r_q_csv)
	testing.expect_value(t, r_q_csv.code, 0)
	testing.expect(t, strings.contains(r_q_csv.stdout, "id,name\n"), r_q_csv.stdout)
	testing.expect(t, strings.contains(r_q_csv.stdout, "1,ada\n"), r_q_csv.stdout)

	r_q_cbor := invoke({"db", "query", store, "--sql", "SELECT id FROM users ORDER BY id", "--to", "cbor"})
	defer run_out_destroy(&r_q_cbor)
	testing.expect_value(t, r_q_cbor.code, 0)
	testing.expect(t, len(r_q_cbor.stdout) > 0 && r_q_cbor.stdout[0] != '[' && r_q_cbor.stdout[0] != '{', "expected binary CBOR output")
	r_chk_cbor := invoke({"check", "--from", "cbor"}, transmute([]u8)r_q_cbor.stdout)
	defer run_out_destroy(&r_chk_cbor)
	testing.expect_value(t, r_chk_cbor.code, 0)

	// `-o` inside a not-yet-created export directory is rejected before creating it.
	new_exp := join_path(t, tmp, "not_created_yet")
	defer delete(new_exp)
	new_exp_out := join_path(t, new_exp, "report.json")
	defer delete(new_exp_out)
	r_bad_new_exp := invoke({"db", "export", store, new_exp, "-o", new_exp_out})
	defer run_out_destroy(&r_bad_new_exp)
	testing.expect_value(t, r_bad_new_exp.code, 2)
}

@(test)
cli_db_search_and_validation :: proc(t: ^testing.T) {
	testkit.deadline(t)

	tmp := make_tmp_dir(t)
	defer drop_tmp_dir(tmp)

	store := join_path(t, tmp, "search.stdb")
	defer delete(store)

	r_init := invoke({"db", "init", store})
	defer run_out_destroy(&r_init)
	testing.expect_value(t, r_init.code, 0)

	r_p1 := invoke_str(
		{"db", "put", store, "services/auth.yaml", "-", "--from", "yaml"},
		"service: auth\ntimeout_ms: \"3000\"\nnote: \"東京タワー\"\n",
	)
	defer run_out_destroy(&r_p1)
	testing.expect_value(t, r_p1.code, 0)

	r_p2 := invoke_str(
		{"db", "put", store, "logs/edge.json", "-", "--from", "json"},
		`{"msg":"connection timeout after 30s on upstream auth-service"}`,
	)
	defer run_out_destroy(&r_p2)
	testing.expect_value(t, r_p2.code, 0)

	r_p3 := invoke_str(
		{"db", "put", store, "data/nodes.csv", "-", "--from", "csv"},
		"id,region,detail\n1,us,healthy\n2,eu,upstream timeout alert\n",
	)
	defer run_out_destroy(&r_p3)
	testing.expect_value(t, r_p3.code, 0)

	// 1. Typo search across formats + compact JSON.
	r_s1 := invoke({"db", "search", store, "timout", "-c"})
	defer run_out_destroy(&r_s1)
	testing.expectf(t, r_s1.code == 0, "db search failed: %s", r_s1.stderr)
	testing.expect(t, strings.contains(r_s1.stdout, `"logs/edge.json"`), r_s1.stdout)
	testing.expect(t, strings.contains(r_s1.stdout, `"services/auth.yaml"`), r_s1.stdout)
	testing.expect(t, strings.contains(r_s1.stdout, `"data/nodes.csv"`), r_s1.stdout)

	// 2. --keys-only vs --values-only.
	r_sk := invoke({"db", "search", store, "timeout", "--keys-only", "-c"})
	defer run_out_destroy(&r_sk)
	testing.expect_value(t, r_sk.code, 0)
	testing.expect(t, strings.contains(r_sk.stdout, `"matched_kind":"key"`), r_sk.stdout)
	testing.expect(t, !strings.contains(r_sk.stdout, `"matched_kind":"value"`), r_sk.stdout)

	r_sv := invoke({"db", "search", store, "timeout", "--values-only", "-c"})
	defer run_out_destroy(&r_sv)
	testing.expect_value(t, r_sv.code, 0)
	testing.expect(t, strings.contains(r_sv.stdout, `"matched_kind":"value"`), r_sv.stdout)
	testing.expect(t, !strings.contains(r_sv.stdout, `"matched_kind":"key"`), r_sv.stdout)

	// 3. -g/--glob, --limit, --to table, --to csv, and short CJK query.
	r_sg := invoke({"db", "search", store, "timeout", "-g", "services/*.yaml", "--limit", "1", "--to", "table"})
	defer run_out_destroy(&r_sg)
	testing.expect_value(t, r_sg.code, 0)
	testing.expect(t, strings.contains(r_sg.stdout, "services/auth.yaml"), r_sg.stdout)
	testing.expect(t, !strings.contains(r_sg.stdout, "logs/edge.json"), r_sg.stdout)

	r_csv := invoke({"db", "search", store, "timeout", "--to", "csv"})
	defer run_out_destroy(&r_csv)
	testing.expect_value(t, r_csv.code, 0)
	testing.expect(t, strings.contains(r_csv.stdout, "path,alias,record_ref,field_path,matched_kind,score,snippet"), r_csv.stdout)

	r_cjk := invoke({"db", "search", store, "東京", "-c"})
	defer run_out_destroy(&r_cjk)
	testing.expect_value(t, r_cjk.code, 0)
	testing.expect(t, strings.contains(r_cjk.stdout, `"services/auth.yaml"`), r_cjk.stdout)

	// 3b. 0-hit search emits clean empty output for `--to csv` (no spurious trailing newline) and `--to table`.
	r_zero_csv := invoke({"db", "search", store, "nonexistent_needle", "--to", "csv"})
	defer run_out_destroy(&r_zero_csv)
	testing.expect_value(t, r_zero_csv.code, 0)
	testing.expect_value(t, r_zero_csv.stdout, "")

	r_zero_tbl := invoke({"db", "search", store, "nonexistent_needle", "--to", "table"})
	defer run_out_destroy(&r_zero_tbl)
	testing.expect_value(t, r_zero_tbl.code, 0)

	// 4. `db index ls` reports built-in trigram index with kind "trigram".
	r_ixls := invoke({"db", "index", "ls", store, "-c"})
	defer run_out_destroy(&r_ixls)
	testing.expect_value(t, r_ixls.code, 0)
	testing.expect(t, strings.contains(r_ixls.stdout, `"name":"_trigram","kind":"trigram"`), r_ixls.stdout)

	// 5. Invalid flag combinations rejected with exit 2.
	for bad_args in ([?][]string{
		{"db", "search", store, "timeout", "--keys-only", "--values-only"},
		{"db", "search", store, "timeout", "--limit", "0"},
		{"db", "search", store, "timeout", "--limit", "-5"},
		{"db", "search", store},
		{"db", "ls", store, "--limit", "5"},
		{"db", "ls", store, "--keys-only"},
	}) {
		rb := invoke(bad_args)
		defer run_out_destroy(&rb)
		testing.expectf(t, rb.code == 2 && len(rb.stderr) > 0, "expected exit 2 for %v, got %d (%q)", bad_args, rb.code, rb.stderr)
	}
}

@(test)
cli_db_formatting_from_file_and_polish :: proc(t: ^testing.T) {
	testkit.deadline(t)

	tmp := make_tmp_dir(t)
	defer drop_tmp_dir(tmp)

	store := join_path(t, tmp, "polish.stdb")
	defer delete(store)

	ri := invoke({"db", "init", store})
	defer run_out_destroy(&ri)
	testing.expect_value(t, ri.code, 0)

	// 1. `db put` falls back to input file extension when logical_path has no extension.
	raw_toml := join_path(t, tmp, "service.toml")
	defer delete(raw_toml)
	testing.expect(t, os.write_entire_file_from_string(raw_toml, "z = 1\na = 2\nwhen = 2026-05-01\n") == nil)
	rp_fb := invoke({"db", "put", store, "service_cfg", raw_toml})
	defer run_out_destroy(&rp_fb)
	testing.expectf(t, rp_fb.code == 0, "db put fallback ext failed: %s", rp_fb.stderr)

	// 2. `db get --to yaml -S` sorts keys and preserves native TOML date facts; `--to table` works directly.
	rg_y := invoke({"db", "get", store, "service_cfg", "--to", "yaml", "-S"})
	defer run_out_destroy(&rg_y)
	testing.expectf(t, rg_y.code == 0, "db get --to yaml -S failed: %s", rg_y.stderr)
	idx_a := strings.index(rg_y.stdout, "a: 2")
	idx_z := strings.index(rg_y.stdout, "z: 1")
	testing.expectf(t, idx_a >= 0 && idx_z > idx_a, "expected sorted YAML keys, got: %q", rg_y.stdout)
	testing.expect(t, strings.contains(rg_y.stdout, "when: !!timestamp 2026-05-01"), rg_y.stdout)

	rg_tbl := invoke({"db", "get", store, "service_cfg", "--to", "table"})
	defer run_out_destroy(&rg_tbl)
	testing.expectf(t, rg_tbl.code == 0, "db get --to table failed: %s", rg_tbl.stderr)
	testing.expect(t, strings.contains(rg_tbl.stdout, "2026-05-01"), rg_tbl.stdout)

	// Put tabular CSV for multi-doc / streaming query format checks.
	rp_csv := invoke_str({"db", "put", store, "items.csv", "-", "--from", "csv", "--infer"}, "id,name\n1,ada\n2,bob\n")
	defer run_out_destroy(&rp_csv)
	testing.expect_value(t, rp_csv.code, 0)

	// `db get --to ndjson` emits row-per-line NDJSON for tabular entries.
	rg_nd := invoke({"db", "get", store, "items", "--to", "ndjson"})
	defer run_out_destroy(&rg_nd)
	testing.expectf(t, rg_nd.code == 0, "db get --to ndjson failed: %s", rg_nd.stderr)
	testing.expect(t, strings.contains(rg_nd.stdout, "{\"id\":1,\"name\":\"ada\"}\n{\"id\":2,\"name\":\"bob\"}\n"), rg_nd.stdout)

	// 3. `db query --to json` streams values (not wrapped in `[...]`); `--to toml`/`--to json:jcs` unwrap 1 doc and refuse !=1; `--to yaml` emits `---` for multi-doc.
	rq_js := invoke({"db", "query", store, "--sql", "SELECT id, name FROM items ORDER BY id", "--to", "json", "-c"})
	defer run_out_destroy(&rq_js)
	testing.expectf(t, rq_js.code == 0, "db query --to json failed: %s", rq_js.stderr)
	testing.expect(t, !strings.has_prefix(strings.trim_space(rq_js.stdout), "["), rq_js.stdout)
	testing.expect(t, strings.contains(rq_js.stdout, `{"id":1,"name":"ada"}`), rq_js.stdout)

	rq_toml1 := invoke({"db", "query", store, "--sql", "SELECT id, name FROM items WHERE id = 1", "--to", "toml"})
	defer run_out_destroy(&rq_toml1)
	testing.expectf(t, rq_toml1.code == 0, "db query --to toml (1 row) failed: %s", rq_toml1.stderr)
	testing.expect(t, strings.contains(rq_toml1.stdout, `name = "ada"`), rq_toml1.stdout)

	rq_toml2 := invoke({"db", "query", store, "--sql", "SELECT id, name FROM items ORDER BY id", "--to", "toml"})
	defer run_out_destroy(&rq_toml2)
	testing.expect(t, rq_toml2.code != 0, "db query --to toml with 2 rows must fail")

	rq_jcs2 := invoke({"db", "query", store, "--sql", "SELECT id FROM items ORDER BY id", "--to", "json:jcs"})
	defer run_out_destroy(&rq_jcs2)
	testing.expect(t, rq_jcs2.code != 0, "db query --to json:jcs with 2 rows must fail")

	rq_yaml2 := invoke({"db", "query", store, "--sql", "SELECT id, name FROM items ORDER BY id", "--to", "yaml"})
	defer run_out_destroy(&rq_yaml2)
	testing.expectf(t, rq_yaml2.code == 0, "db query --to yaml (2 rows) failed: %s", rq_yaml2.stderr)
	testing.expect(t, strings.contains(rq_yaml2.stdout, "---\n"), rq_yaml2.stdout)

	// 4. `-f`/`--from-file` on `db query` (auto-selecting --sq for `.sq`!) and `db edit`.
	sq_file := join_path(t, tmp, "q.sq")
	defer delete(sq_file)
	testing.expect(t, os.write_entire_file_from_string(sq_file, "for r in sources.items where r.id == 2 { yield r.name }\n") == nil)
	rq_f := invoke({"db", "query", store, "-f", sq_file, "-r"})
	defer run_out_destroy(&rq_f)
	testing.expectf(t, rq_f.code == 0, "db query -f .sq failed: %s", rq_f.stderr)
	testing.expect_value(t, rq_f.stdout, "bob\n")

	ed_file := join_path(t, tmp, "ed.jq")
	defer delete(ed_file)
	testing.expect(t, os.write_entire_file_from_string(ed_file, ".z = 99\n") == nil)
	re_f := invoke({"db", "edit", store, "service_cfg", "-f", ed_file})
	defer run_out_destroy(&re_f)
	testing.expectf(t, re_f.code == 0, "db edit -f failed: %s", re_f.stderr)
	rg_ed := invoke({"db", "get", store, "service_cfg", "--to", "json", "-c"})
	defer run_out_destroy(&rg_ed)
	testing.expect_value(t, rg_ed.code, 0)
	testing.expect(t, strings.contains(rg_ed.stdout, `"z":99`), rg_ed.stdout)

	// 5. `-C`/`-M` accepted on output actions (`db query`), rejected on non-output (`db rm`); tabular `--to csv -c` rejected; offending non-db flag named; `db index` error hints `stury help db index`.
	rq_m := invoke({"db", "query", store, "--file", "service_cfg", "-M", ".z"})
	defer run_out_destroy(&rq_m)
	testing.expect_value(t, rq_m.code, 0)
	testing.expect_value(t, rq_m.stdout, "99\n")

	r_bad_c := invoke({"db", "rm", store, "service_cfg", "-C"})
	defer run_out_destroy(&r_bad_c)
	testing.expect_value(t, r_bad_c.code, 2)

	r_bad_csv_c := invoke({"db", "query", store, "--sql", "SELECT id FROM items", "--to", "csv", "-c"})
	defer run_out_destroy(&r_bad_csv_c)
	testing.expect_value(t, r_bad_csv_c.code, 2)

	r_non_db := invoke({"db", "ls", store, "--slurp"})
	defer run_out_destroy(&r_non_db)
	testing.expect_value(t, r_non_db.code, 2)
	testing.expect(t, strings.contains(r_non_db.stderr, "--slurp"), r_non_db.stderr)

	r_idx_hint := invoke({"db", "index", "add", store, "--bogus-flag"})
	defer run_out_destroy(&r_idx_hint)
	testing.expect_value(t, r_idx_hint.code, 2)
	testing.expect(t, strings.contains(r_idx_hint.stderr, "stury help db index"), r_idx_hint.stderr)

	// 6. `db sync` honors project config `[files].exclude` via `--config`.
	sync_dir := join_path(t, tmp, "sync_cfg")
	defer delete(sync_dir)
	testing.expect(t, os.make_directory_all(sync_dir) == nil)
	keep_p := join_path(t, sync_dir, "keep.json")
	skip_p := join_path(t, sync_dir, "skip.json")
	cfg_toml := join_path(t, tmp, "stury.toml")
	defer delete(keep_p); defer delete(skip_p); defer delete(cfg_toml)
	testing.expect(t, os.write_entire_file_from_string(keep_p, `{"ok":1}`) == nil)
	testing.expect(t, os.write_entire_file_from_string(skip_p, `{"ok":2}`) == nil)
	testing.expect(t, os.write_entire_file_from_string(cfg_toml, "[files]\nexclude = [\"skip.json\"]\n") == nil)

	r_sy_cfg := invoke({"db", "sync", store, sync_dir, "--config", cfg_toml})
	defer run_out_destroy(&r_sy_cfg)
	testing.expectf(t, r_sy_cfg.code == 0, "db sync --config failed: %s", r_sy_cfg.stderr)
	testing.expect(t, strings.contains(r_sy_cfg.stdout, `"added": 1`), r_sy_cfg.stdout)
	r_ls_cfg := invoke({"db", "ls", store})
	defer run_out_destroy(&r_ls_cfg)
	testing.expect(t, strings.contains(r_ls_cfg.stdout, `"keep.json"`))
	testing.expect(t, !strings.contains(r_ls_cfg.stdout, `"skip.json"`))

	// 7. `db query --to bstury` with 0 results fails cleanly instead of exiting 0 with 0 bytes.
	rq_bst0 := invoke({"db", "query", store, "--sql", "SELECT id FROM items WHERE id = 999", "--to", "bstury"})
	defer run_out_destroy(&rq_bst0)
	testing.expect(t, rq_bst0.code != 0, "empty db query --to bstury must fail")
	testing.expect_value(t, len(rq_bst0.stdout), 0)
	testing.expect(t, strings.contains(rq_bst0.stderr, "bstury"), rq_bst0.stderr)

	// 8. `db edit -f` and `db query -f` report their own subcommand in read-error diagnostics.
	missing_f := join_path(t, tmp, "does_not_exist.sq")
	defer delete(missing_f)
	re_miss := invoke({"db", "edit", store, "service_cfg", "-f", missing_f})
	defer run_out_destroy(&re_miss)
	testing.expect_value(t, re_miss.code, 2)
	testing.expect(t, strings.contains(re_miss.stderr, "stury: db edit:"), re_miss.stderr)

	rq_miss := invoke({"db", "query", store, "-f", missing_f})
	defer run_out_destroy(&rq_miss)
	testing.expect_value(t, rq_miss.code, 2)
	testing.expect(t, strings.contains(rq_miss.stderr, "stury: db query:"), rq_miss.stderr)

	// 9. `-C/--color-output` on `db` requires `--to table` (rejected on JSON/JCS/binary outputs).
	for bad_c_args in ([?][]string{
		{"db", "ls", store, "-C"},
		{"db", "query", store, "--file", "service_cfg", "-C", ".z"},
		{"db", "query", store, "--sql", "SELECT id FROM items WHERE id = 1", "--to", "json:jcs", "-C"},
		{"db", "query", store, "--sql", "SELECT id FROM items WHERE id = 1", "--to", "cbor", "-C"},
	}) {
		rbc := invoke(bad_c_args)
		defer run_out_destroy(&rbc)
		testing.expectf(t, rbc.code == 2 && strings.contains(rbc.stderr, "--to table"), "expected exit 2 for %v, got %d (%q)", bad_c_args, rbc.code, rbc.stderr)
	}
	r_tbl_c := invoke({"db", "ls", store, "--to", "table", "-C"})
	defer run_out_destroy(&r_tbl_c)
	testing.expectf(t, r_tbl_c.code == 0, "db ls --to table -C failed: %s", r_tbl_c.stderr)
}
