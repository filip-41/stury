package engine_tests

import "core:mem"
import "core:strings"
import "core:testing"
import "stury:engine"
import "stury:formats/hcl"
import "stury:formats/json"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"
import "stury:lang/jq"
import "stury:lang/sql"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:testkit"

@(private = "file")
eval_doc_jq_str :: proc(t: ^testing.T, doc: tape.Document, prog: ^jq.Program, a: mem.Allocator, loc := #caller_location) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, a)
	d := doc
	err := eval_doc_jq_compact(prog, &d, {}, {fn = sb_emit, data = &sb})
	testing.expect_value(t, err, engine.Exec_Error.None, loc = loc)
	return strings.to_string(sb)
}

@(private = "file")
eval_doc_sql_str :: proc(t: ^testing.T, doc: tape.Document, prog: ^sql.Program, a: mem.Allocator, loc := #caller_location) -> string {
	h: query.Heap
	query.heap_init(&h, a)
	defer {
		testing.expect_value(t, query.heap_live(&h), u64(0), loc = loc)
		query.heap_destroy(&h)
	}
	root, st := query.document_value(&h, doc, owned = false)
	testing.expect_value(t, st, query.Status.Ok, loc = loc)
	defer query.release(&h, root)

	Ctx :: struct {
		h:  ^query.Heap,
		sb: strings.Builder,
	}
	cx := Ctx{h = &h}
	strings.builder_init(&cx.sb, a)
	on_row :: proc(raw: rawptr, v: query.Value) -> bool {
		c := (^Ctx)(raw)
		defer query.release(c.h, v)
		if query.write_json(c.h, &c.sb.buf, v, {}) != .Ok {
			return false
		}
		strings.write_byte(&c.sb, '\n')
		return true
	}
	run: sql.Run
	end := sql.run_init(&run, prog, &h)
	defer sql.run_destroy(&run)
	if end == .Done {
		end = sql.run_doc(&run, root, false, on_row, &cx)
	}
	if end == .Done {
		end = sql.run_finish(&run, on_row, &cx)
	}
	testing.expect_value(t, end, query.Run_End.Done, loc = loc)
	return strings.to_string(cx.sb)
}

@(test)
comment_invariance_jsonc_yaml_toml_hcl_xml :: proc(t: ^testing.T) {
	testkit.deadline(t)

	ta: mem.Tracking_Allocator
	mem.tracking_allocator_init(&ta, context.allocator)
	defer {
		testing.expect_value(t, len(ta.allocation_map), 0)
		testing.expect_value(t, len(ta.bad_free_array), 0)
		mem.tracking_allocator_destroy(&ta)
	}
	a := mem.tracking_allocator(&ta)
	orig_alloc := context.allocator
	context.allocator = a
	defer context.allocator = orig_alloc

	Case :: struct {
		name:      string,
		spec:      engine.Spec,
		bare:      string,
		commented: string,
		jq_expr:   string,
		sql_expr:  string,
	}

	cases := [?]Case{
		{
			name = "jsonc",
			spec = json.Spec.Jsonc,
			bare = `{"items":[{"id":1,"dept":"eng","val":10,"ok":true},{"id":2,"dept":"ops","val":25,"ok":false},{"id":3,"dept":"eng","val":15,"ok":true}]}`,
			commented = `// leading header comment
{
  /* key comment */ "items" /* before colon */ : /* after colon */ [
    // item 0
    { "id" : 1 /* inline */, "dept": "eng", "val": 10, "ok": true /* tail */ },
    /* between elements */
    { "id": 2, "dept": /* mid */ "ops", "val": 25, "ok": false },
    { "id": 3, "dept": "eng", "val": 15, "ok": true } // trailing
  ] /* end array */
} // trailing EOF comment
`,
			jq_expr  = `.items[] | select(.ok) | {id, val}`,
			sql_expr = `SELECT dept, COUNT(*) AS cnt, SUM(val) AS tot FROM _.items GROUP BY dept ORDER BY tot DESC`,
		},
		{
			name = "yaml",
			spec = yaml.Spec.Yaml_1_2,
			bare = "items:\n  - id: 1\n    dept: eng\n    val: 10\n    ok: true\n  - id: 2\n    dept: ops\n    val: 25\n    ok: false\n  - id: 3\n    dept: eng\n    val: 15\n    ok: true\n",
			commented = "# leading YAML comment\n---\nitems: # sequence key\n  # before first item\n  - id: 1 # inline int\n    dept: eng # inline string\n    val: 10\n    ok: true\n  # between items\n  - id: 2\n    dept: ops\n    val: 25 # mid\n    ok: false\n  - id: 3\n    dept: eng\n    val: 15\n    ok: true\n# trailing comment\n...\n",
			jq_expr  = `.items[] | select(.ok) | {id, val}`,
			sql_expr = `SELECT dept, COUNT(*) AS cnt, SUM(val) AS tot FROM _.items GROUP BY dept ORDER BY tot DESC`,
		},
		{
			name = "toml",
			spec = toml.Spec.Toml_1_1,
			bare = "[[items]]\nid = 1\ndept = \"eng\"\nval = 10\nok = true\n[[items]]\nid = 2\ndept = \"ops\"\nval = 25\nok = false\n[[items]]\nid = 3\ndept = \"eng\"\nval = 15\nok = true\n",
			commented = "# TOML top comment\n[[items]] # first table\nid = 1 # int\ndept = \"eng\" # str\nval = 10\nok = true\n\n# second table\n[[items]]\nid = 2\ndept = \"ops\"\nval = 25\nok = false\n\n[[items]] # third table\nid = 3\ndept = \"eng\"\nval = 15\nok = true\n# EOF comment\n",
			jq_expr  = `.items[] | select(.ok) | {id, val}`,
			sql_expr = `SELECT dept, COUNT(*) AS cnt, SUM(val) AS tot FROM _.items GROUP BY dept ORDER BY tot DESC`,
		},
		{
			name = "hcl",
			spec = hcl.Spec.Hcl,
			bare = "items = [\n  { id = 1, dept = \"eng\", val = 10, ok = true },\n  { id = 2, dept = \"ops\", val = 25, ok = false },\n  { id = 3, dept = \"eng\", val = 15, ok = true },\n]\n",
			commented = "# hash top comment\n// slash top comment\n/* block top comment */\nitems /* k */ = /* eq */ [\n  # inside tuple\n  { id = 1 /* inline */, dept = \"eng\", val = 10, ok = true }, // line\n  /* middle */ { id = 2, dept = \"ops\", val = 25, ok = false },\n  { id = 3, dept = \"eng\", val = 15, ok = true } # trailing\n]\n/* eof */\n",
			jq_expr  = `.items[] | select(.ok) | {id, val}`,
			sql_expr = `SELECT dept, COUNT(*) AS cnt, SUM(val) AS tot FROM _.items GROUP BY dept ORDER BY tot DESC`,
		},
		{
			name = "xml",
			spec = xml.Spec.Xml,
			bare = `<root><item><id>1</id><dept>eng</dept><val>10</val></item><item><id>2</id><dept>ops</dept><val>25</val></item></root>`,
			commented = "<!-- prolog comment -->\n<root><!-- root inner -->\n  <!-- before item 1 --><item><id>1</id><!-- between fields --><dept>eng</dept><val>10</val></item>\n  <!-- between items -->\n  <item><id>2</id><dept>ops</dept><val>25</val></item>\n<!-- before close --></root>\n<!-- epilog comment -->\n",
			jq_expr  = `.root.item[] | {id, dept, val}`,
			sql_expr = `SELECT dept, COUNT(*) AS cnt FROM _.root.item GROUP BY dept ORDER BY dept`,
		},
	}

	for c in cases {
		bare_bytes := transmute([]u8)c.bare
		comm_bytes := transmute([]u8)c.commented

		testing.expectf(t, engine.validate(bare_bytes, c.spec, {}, a) == nil, "%s bare validate failed", c.name)
		testing.expectf(t, engine.validate(comm_bytes, c.spec, {}, a) == nil, "%s commented validate failed", c.name)

		// 1. Parsed values serialized to canonical JSON must match byte-for-byte.
		bare_json, _, bferr := engine.format(bare_bytes, c.spec, json.Spec.Json, {}, {}, a)
		testing.expectf(t, bferr == nil, "%s bare format failed: %v", c.name, bferr)
		defer delete(bare_json, a)

		comm_json, _, cferr := engine.format(comm_bytes, c.spec, json.Spec.Json, {}, {}, a)
		testing.expectf(t, cferr == nil, "%s commented format failed: %v", c.name, cferr)
		defer delete(comm_json, a)
		testing.expectf(t, string(bare_json) == string(comm_json), "%s JSON mismatch:\nbare: %s\ncomm: %s", c.name, string(bare_json), string(comm_json))

		// 2. Built documents must agree under both jq and SQL evaluation.
		bare_doc, bderr := engine.build(bare_bytes, c.spec, {}, a)
		testing.expectf(t, bderr == nil, "%s bare build failed: %v", c.name, bderr)
		defer tape.destroy(&bare_doc)

		comm_doc, cderr := engine.build(comm_bytes, c.spec, {}, a)
		testing.expectf(t, cderr == nil, "%s commented build failed: %v", c.name, cderr)
		defer tape.destroy(&comm_doc)

		jq_prog, jq_errs := jq.compile(c.jq_expr, {}, a)
		testing.expectf(t, len(jq_errs) == 0, "%s jq compile failed: %v", c.name, jq_errs)
		defer jq.destroy_program(jq_prog)

		bare_jq := eval_doc_jq_str(t, bare_doc, jq_prog, a)
		defer delete(bare_jq, a)
		comm_jq := eval_doc_jq_str(t, comm_doc, jq_prog, a)
		defer delete(comm_jq, a)
		testing.expectf(t, bare_jq == comm_jq && len(bare_jq) > 0, "%s jq mismatch:\nbare: %s\ncomm: %s", c.name, bare_jq, comm_jq)

		sql_prog, sql_err := sql.compile(c.sql_expr, {}, a)
		testing.expectf(t, sql_err.kind == .None, "%s sql compile failed: %v", c.name, sql_err)
		defer sql.destroy_program(sql_prog)

		bare_sql := eval_doc_sql_str(t, bare_doc, sql_prog, a)
		defer delete(bare_sql, a)
		comm_sql := eval_doc_sql_str(t, comm_doc, sql_prog, a)
		defer delete(comm_sql, a)
		testing.expectf(t, bare_sql == comm_sql && len(bare_sql) > 0, "%s sql mismatch:\nbare: %s\ncomm: %s", c.name, bare_sql, comm_sql)

		// 3. Demand-pruned engine execution (skipping/streaming walk) must also match jq output.
		jq_plan := jq.analyze(jq_prog, {}, a)
		defer jq.destroy_plan(&jq_plan)
		dec := engine.decide(&jq_plan.contract, c.spec, .Single, {})

		sb_bare: strings.Builder; strings.builder_init(&sb_bare, a); defer strings.builder_destroy(&sb_bare)
		sb_comm: strings.Builder; strings.builder_init(&sb_comm, a); defer strings.builder_destroy(&sb_comm)
		rb := engine.execute(&jq_plan.contract, &dec, bare_bytes, {eval = eval_doc_jq_compact, eval_ctx = jq_prog, emit = {fn = sb_emit, data = &sb_bare}, allocator = a})
		rc := engine.execute(&jq_plan.contract, &dec, comm_bytes, {eval = eval_doc_jq_compact, eval_ctx = jq_prog, emit = {fn = sb_emit, data = &sb_comm}, allocator = a})
		testing.expect_value(t, rb.err, engine.Exec_Error.None)
		testing.expect_value(t, rc.err, engine.Exec_Error.None)
		testing.expectf(t, strings.to_string(sb_bare) == strings.to_string(sb_comm), "%s demand jq mismatch:\nbare: %s\ncomm: %s", c.name, strings.to_string(sb_bare), strings.to_string(sb_comm))
	}
}
