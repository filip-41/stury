package sql_tests

import "core:mem"
import "core:strings"
import "core:testing"
import "stury:formats/json"
import "stury:lang/jq"
import "stury:lang/sql"
import "stury:lib/core/tape"
import "stury:lib/query"
import "stury:stury"
import "stury:testkit"

@(private = "file")
plan_has_path :: proc(s: ^query.Source_Demand, want_steps: []tape.Step) -> bool {
	for p in s.paths {
		if tape.steps_equal(p.steps, want_steps) {
			return true
		}
	}
	return false
}

// Verifies `compose_sql_plan` keeps inner demands synced with runtime `build_select_row`,
// propagates `out_need.facts`, and executes safely on partial `json.scan` documents without `.Tainted`.
@(test)
compose_sql_plan_runtime_sync_and_safety :: proc(t: ^testing.T) {
	testkit.deadline(t)

	reg := stury.embed_registry()
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer {
		testing.expectf(
			t,
			len(track.allocation_map) == 0 && len(track.bad_free_array) == 0,
			"leaks=%d bad_frees=%d",
			len(track.allocation_map),
			len(track.bad_free_array),
		)
		mem.tracking_allocator_destroy(&track)
	}
	alloc := mem.tracking_allocator(&track)

	doc_src := `[{"id":1,"name":"alice","secret":"s1","active":true,"score":20},{"id":2,"name":"bob","secret":"s2","active":false,"score":10}]`

	// 1. Partial `json.scan` driven by `jq.analyze` succeeds with ZERO `.Tainted` for `.name`, `keys`, and `length`.
	for tc in ([?][2]string{
		{`~sql("SELECT id, name, secret FROM _ WHERE active = true ORDER BY score") | .name`, `"alice"`},
		{`~sql("SELECT id, name, secret FROM _ WHERE active = true ORDER BY score") | keys`, `["id","name","secret"]`},
		{`~sql("SELECT id, name, secret FROM _ WHERE active = true ORDER BY score") | length`, `3`},
	}) {
		prog, errs := jq.compile(tc[0], {embed = &reg}, alloc)
		testing.expectf(t, len(errs) == 0, "compile %s: %v", tc[0], errs)
		defer jq.destroy_program(prog)

		plan := jq.analyze(prog, allocator = alloc)
		defer jq.destroy_plan(&plan)

		doc: tape.Document
		if plan.main.mode == .Partial {
			paths := make([][]tape.Step, len(plan.main.paths), alloc)
			grains := make([]tape.Grain, len(plan.main.paths), alloc)
			for p, i in plan.main.paths {
				paths[i] = p.steps
				grains[i] = p.grain
			}
			dem, derr := tape.demand_of(paths, grains, allocator = alloc)
			delete(paths, alloc)
			delete(grains, alloc)
			testing.expect(t, derr == nil)
			defer tape.destroy(&dem)
			sd, serr := json.scan(transmute([]u8)doc_src, &dem, .Json, allocator = alloc)
			testing.expect(t, serr == nil)
			doc = sd
		} else {
			bd, berr := json.build(transmute([]u8)doc_src, .Json, allocator = alloc)
			testing.expect(t, berr == nil)
			doc = bd
		}

		h: query.Heap
		query.heap_init(&h, alloc)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		root, rst := query.document_value(&h, doc, true)
		testing.expect_value(t, rst, query.Status.Ok)
		defer query.release(&h, root)

		col := Collected{h = &h, rows = make([dynamic]string, 0, 2, alloc), alloc = alloc}
		defer destroy_collected(&col)
		run: jq.Run
		jq.run_init(&run, prog, &h, nil)
		defer jq.run_destroy(&run)
		end := jq.run_value(&run, query.retain(root), proc(raw: rawptr, v: query.Value, hp: ^query.Heap) -> bool {
			c := (^Collected)(raw)
			defer query.release(hp, v)
			buf := make([dynamic]u8, 0, 32, c.alloc)
			_ = query.write_json(hp, &buf, v, {})
			append(&c.rows, string(buf[:]))
			return true
		}, &col)
		testing.expect_value(t, end, jq.Run_End.Done)
		testing.expect_value(t, len(col.rows), 1)
		if len(col.rows) == 1 {
			testing.expect_value(t, col.rows[0], tc[1])
		}
	}

	// 2. Direct `compose_plan` propagates `out_need.facts` while keeping plan/runtime in sync.
	{
		prov := sql.embed_provider()
		ep, eerr := query.compile_embed(&reg, .Sql, {
			src       = `SELECT id, name FROM _`,
			allocator = alloc,
		})
		testing.expect_value(t, eerr.kind, query.Compile_Error_Kind.None)
		defer query.destroy_embed_program(&ep)
		name_step := [1]tape.Step{tape.Name("name")}
		out_p := [1]query.Demand_Path{{steps = name_step[:], grain = .Whole}}
		cplan, cok := prov.compose_plan(ep.handle, {mode = .Partial, paths = out_p[:], facts = true}, nil, alloc)
		testing.expect(t, cok)
		defer query.destroy_plan(&cplan)
		testing.expect(t, cplan.main.facts)
		testing.expect(t, plan_has_path(&cplan.main, {tape.Name("id")}))
		testing.expect(t, plan_has_path(&cplan.main, {tape.Name("name")}))
	}

	// 3. Unreferenced runtime errors (`1/0`, missing column under `!permissive`) still surface cleanly.
	for bad_filter in ([?]string{
		`~sql("SELECT id, 1/0 AS bad, name FROM _") | .name`,
		`~sql("SELECT id, missing_col, name FROM _") | .name`,
	}) {
		p, errs := jq.compile(bad_filter, {embed = &reg}, alloc)
		testing.expectf(t, len(errs) == 0, "compile %s: %v", bad_filter, errs)
		defer jq.destroy_program(p)

		h: query.Heap
		query.heap_init(&h, alloc)
		defer {
			query.clear_error(&h)
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		d, derr := json.build(transmute([]u8)string(`[{"id":1,"name":"alice"}]`), .Json, allocator = alloc)
		testing.expect(t, derr == nil)
		root, _ := query.document_value(&h, d, true)
		defer query.release(&h, root)

		run: jq.Run
		jq.run_init(&run, p, &h, nil)
		defer jq.run_destroy(&run)
		end := jq.run_value(&run, query.retain(root), proc(_: rawptr, v: query.Value, hp: ^query.Heap) -> bool {
			query.release(hp, v)
			return true
		}, nil)
		testing.expect_value(t, end, jq.Run_End.Failed)
	}
}

@(test)
where_pushdown_into_from_jq_and_jsonpath :: proc(t: ^testing.T) {
	testkit.deadline(t)

	reg := stury.embed_registry()
	items_doc := `{"items":[{"id":1,"p":5,"tag":"go","note":"low"},{"id":2,"p":15,"tag":"drop","note":"skip"},{"id":3,"p":20,"tag":"rust","note":null},{"id":4,"p":25,"tag":"zig","note":"ok"},{"id":5,"p":null,"tag":"go","note":"np"}]}`

	expect_sql_cases(t, []Sql_Case{
		// Streaming `FROM ~jq(...)` with >=, !=, IS NOT NULL, and 3-valued NULL handling.
		{
			sql = `SELECT id, tag FROM ~jq('.items[]') WHERE p >= 10 AND tag != 'drop' AND note IS NOT NULL ORDER BY id`,
			doc = items_doc,
			want = {`{"id":4,"tag":"zig"}`},
			copts = {embed = &reg},
		},
		// Streaming `FROM ~jsonpath(...)` with <, IS NULL, and non-outer `$param`.
		{
			sql = `SELECT id FROM ~jsonpath('$.items[*]') WHERE p < $max_p AND note IS NULL ORDER BY id`,
			doc = items_doc,
			want = {`{"id":3}`},
			params_names = {"max_p"},
			params_jsons = {"30"},
			copts = {embed = &reg, visible_vars = {"max_p"}},
		},
		// `col_aliases` on `FROM ~jq(...) AS t(col)` (streaming & deferred CTE).
		{
			sql = `SELECT t.tag FROM ~jq('.tags[]') AS t(tag) WHERE t.tag = 'go' OR t.tag = 'rust'`,
			doc = `{"tags":["py","go","zig"]}`,
			want = {`{"tag":"go"}`},
			copts = {embed = &reg},
		},
		{
			sql = `SELECT t.tag FROM ~jq('.tags[]') AS t(tag) WHERE t.tag = 'go'`,
			doc = `{"tags":["py","go","zig"]}`,
			want = {`{"tag":"go"}`},
			copts = {embed = &reg},
		},
		{
			sql = `WITH cte AS (SELECT it.item.id AS id, it.item.p AS p FROM ~jq('.items[]') AS it(item) WHERE it.item.p >= 20 AND it.item.note IS NOT NULL) SELECT id, p FROM cte ORDER BY id`,
			doc = items_doc,
			want = {`{"id":4,"p":25}`},
			copts = {embed = &reg},
		},
		// Wrapper column `AS t(col)` regression guards (`col` shadowing, quoted `"col"`, missing `"other"`, scalar `.value`).
		{
			sql = `SELECT t.col FROM ~jq('.items[]') AS t(col) WHERE t.col = 1`,
			doc = `{"items":[{"col":1}]}`,
			want = {},
			copts = {embed = &reg},
		},
		{
			sql = `SELECT t."col" AS c FROM ~jq('.items[]') AS t(col) WHERE t."col" IS NOT NULL`,
			doc = `{"items":[{"id":1}]}`,
			want = {`{"c":{"id":1}}`},
			copts = {embed = &reg},
		},
		{
			sql = `SELECT t.col FROM ~jq('.items[]') AS t(col) WHERE t."other" = 1`,
			doc = `{"items":[{"other":1}]}`,
			want_end = .Failed,
			copts = {embed = &reg},
		},
		{
			sql = `SELECT t.col FROM ~jq('.items[]') AS t(col) WHERE t.col.value = 5`,
			doc = `{"items":[5]}`,
			want = {},
			copts = {embed = &reg},
		},
		// Deferred `FROM ~jq('...', aux)` with mixed pushable + non-pushable conjuncts.
		{
			sql = `SELECT id, p FROM ~jq('.items[]', src) WHERE p >= 15 AND p + 5 = 30 ORDER BY id`,
			doc = `null`,
			aux_names = {"src"},
			aux_jsons = {items_doc},
			want = {`{"id":4,"p":25}`},
			copts = {embed = &reg},
		},
		// RIGHT JOIN must NOT push `o.v IS NULL` into `FROM ~jq(...)` before the join!
		{
			sql = `SELECT o.id AS oid, r.id AS rid FROM ~jq('.left[]') AS o RIGHT JOIN rhs r ON o.id = r.id WHERE o.v IS NULL ORDER BY rid`,
			doc = `{"left":[{"id":1,"v":10}]}`,
			aux_names = {"rhs"},
			aux_jsons = {`[{"id":1},{"id":2}]`},
			want = {`{"oid":null,"rid":2}`},
			copts = {embed = &reg},
		},
		// Left-to-right `AND` short-circuiting: never hoist `tag = 'none'` ahead of `(1/0 = 1)`!
		{
			sql = `SELECT id FROM ~jq('.items[]') WHERE (1/0 = 1) AND tag = 'none'`,
			doc = items_doc,
			want_end = .Failed,
			copts = {embed = &reg},
		},
		// Earlier `tag = 'none'` DOES short-circuit later `(1/0 = 1)` when pushed into `embed_where`.
		{
			sql = `SELECT id FROM ~jq('.items[]') WHERE tag = 'none' AND (1/0 = 1)`,
			doc = items_doc,
			want = {},
			copts = {embed = &reg},
		},
		// Join `pre_where` also preserves left-to-right `AND` error semantics.
		{
			sql = `SELECT l.id FROM _ l JOIN rhs r ON l.id = r.id WHERE (1/0 = 1) AND l.tag = 'none'`,
			doc = `[{"id":1,"tag":"go"}]`,
			aux_names = {"rhs"},
			aux_jsons = {`[{"id":1}]`},
			want_end = .Failed,
		},
	})

	// Preserve `saw_str_num_cmp` and `plan.doc_plan` demands when predicate is pushed into `embed_where`.
	{
		prog, cerr := sql.compile(`SELECT id FROM ~jq('.items[]') WHERE p = 10`, {embed = &reg})
		testing.expect_value(t, cerr.kind, query.Compile_Error_Kind.None)
		defer sql.destroy_program(prog)

		testing.expect(t, prog.stmt.embed_where != nil)
		testing.expect(t, plan_has_path(&prog.doc_plan.main, {tape.Name("items"), tape.All{}, tape.Name("id")}))
		testing.expect(t, plan_has_path(&prog.doc_plan.main, {tape.Name("items"), tape.All{}, tape.Name("p")}))

		h: query.Heap
		query.heap_init(&h, context.allocator)
		defer {
			testing.expect_value(t, query.heap_live(&h), u64(0))
			query.heap_destroy(&h)
		}
		d, derr := json.build(transmute([]u8)string(`{"items":[{"id":1,"p":"10"},{"id":2,"p":10}]}`), .Json)
		testing.expect(t, derr == nil)
		root, _ := query.document_value(&h, d, true)
		defer query.release(&h, root)

		col := Collected{h = &h, rows = make([dynamic]string), alloc = context.allocator}
		defer destroy_collected(&col)
		run: sql.Run
		testing.expect_value(t, sql.run_init(&run, prog, &h), query.Run_End.Done)
		defer sql.run_destroy(&run)
		testing.expect_value(t, sql.run_doc(&run, root, false, collect_cb, &col), query.Run_End.Done)
		testing.expect_value(t, sql.run_finish(&run, collect_cb, &col), query.Run_End.Done)
		testing.expect(t, sql.run_saw_str_num_cmp(&run))
		testing.expect_value(t, len(col.rows), 1)
		if len(col.rows) == 1 {
			testing.expect_value(t, col.rows[0], `{"id":2}`)
		}
	}
}

@(test)
smaller_table_hash_swap_and_unnest_guards :: proc(t: ^testing.T) {
	testkit.deadline(t)

	// Build a 100-row right table and a small 4-row left table (len(left)*2 < len(right) && len(right) > 64).
	rb := strings.builder_make()
	defer strings.builder_destroy(&rb)
	strings.write_byte(&rb, '[')
	for i in 0 ..< 100 {
		if i > 0 { strings.write_byte(&rb, ',') }
		strings.write_string(&rb, `{"k":`)
		strings.write_int(&rb, i % 50)
		strings.write_string(&rb, `,"r":"r`)
		strings.write_int(&rb, i)
		strings.write_string(&rb, `"}`)
	}
	strings.write_byte(&rb, ']')
	big_right := strings.to_string(rb)

	small_left := `[{"k":2,"l":"a","keep":true},{"k":999,"l":"b","keep":true},{"k":1,"l":"c","keep":false},{"k":888,"l":"d","keep":true}]`

	expect_sql_cases(t, []Sql_Case{
		// Materialized INNER join (via CTE) triggers left-side hash build swap with 1-to-many matches + residual.
		{
			sql = `WITH lhs AS (SELECT k, l FROM _) SELECT l.k, l.l, r.r FROM lhs l JOIN rhs r ON l.k = r.k AND r.r != 'r2' ORDER BY l.l, r.r`,
			doc = small_left,
			aux_names = {"rhs"},
			aux_jsons = {big_right},
			want = {`{"k":2,"l":"a","r":"r52"}`, `{"k":1,"l":"c","r":"r1"}`, `{"k":1,"l":"c","r":"r51"}`},
		},
		// Materialized LEFT join preserves left-input order on unmatched rows and honors `s.pre_where` (`l.keep = true`).
		{
			sql = `WITH lhs AS (SELECT k, l, keep FROM _) SELECT l.l, r.r FROM lhs l LEFT JOIN rhs r ON l.k = r.k WHERE l.keep = true`,
			doc = small_left,
			aux_names = {"rhs"},
			aux_jsons = {big_right},
			want = {
				`{"l":"a","r":"r2"}`,
				`{"l":"a","r":"r52"}`,
				`{"l":"b","r":null}`,
				`{"l":"d","r":null}`,
			},
			copts = {permissive = false},
		},
		// Materialized LEFT join without pre_where preserves unmatched left order.
		{
			sql = `WITH lhs AS (SELECT k, l FROM _) SELECT l.l, r.r FROM lhs l LEFT JOIN rhs r ON l.k = r.k`,
			doc = small_left,
			aux_names = {"rhs"},
			aux_jsons = {big_right},
			want = {
				`{"l":"c","r":"r1"}`,
				`{"l":"a","r":"r2"}`,
				`{"l":"c","r":"r51"}`,
				`{"l":"a","r":"r52"}`,
				`{"l":"b","r":null}`,
				`{"l":"d","r":null}`,
			},
		},
		// Materialized RIGHT join preserves unmatched right row order.
		{
			sql = `SELECT l.l, r.r FROM _ l RIGHT JOIN rhs r ON l.k = r.k WHERE r.k < 3 ORDER BY r.r`,
			doc = `[{"k":1,"l":"only1"}]`,
			aux_names = {"rhs"},
			aux_jsons = {big_right},
			want = {
				`{"l":null,"r":"r0"}`,
				`{"l":"only1","r":"r1"}`,
				`{"l":null,"r":"r2"}`,
				`{"l":null,"r":"r50"}`,
				`{"l":"only1","r":"r51"}`,
				`{"l":null,"r":"r52"}`,
			},
		},
		// Empty left / all-fail pre_where with large right (0*2 < 100) for INNER and LEFT.
		{
			sql = `WITH lhs AS (SELECT k FROM _) SELECT r.r FROM lhs l JOIN rhs r ON l.k = r.k`,
			doc = `[]`,
			aux_names = {"rhs"},
			aux_jsons = {big_right},
			want = {},
		},
		{
			sql = `WITH lhs AS (SELECT k, keep FROM _) SELECT l.k FROM lhs l LEFT JOIN rhs r ON l.k = r.k WHERE l.keep = true`,
			doc = `[{"k":1,"keep":false}]`,
			aux_names = {"rhs"},
			aux_jsons = {big_right},
			want = {},
		},
		// UNNEST WITH ORDINALITY preserves original ordinalities when filtered.
		{
			sql = `SELECT o.id, t.tag, t.pos FROM _ o, UNNEST(o.tags) WITH ORDINALITY AS t(tag, pos) WHERE t.tag = 'c'`,
			doc = `[{"id":1,"tags":["a","b","c"]}]`,
			want = {`{"id":1,"tag":"c","pos":3}`},
		},
		// Standalone FROM UNNEST WITH ORDINALITY preserves ordinality under WHERE filter.
		{
			sql = `SELECT t.tag, t.pos FROM UNNEST(tags) WITH ORDINALITY AS t(tag, pos) WHERE t.tag = 'b'`,
			doc = `{"tags":["a","b","c"]}`,
			want = {`{"tag":"b","pos":2}`},
		},
	})
}
