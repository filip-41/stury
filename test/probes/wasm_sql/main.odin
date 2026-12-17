package wasm_sql_probe

import "stury:lang/jq"
import "stury:formats/json"
import "stury:lang/jsonpath"
import "stury:lib/query"
import "stury:lang/sql"
import wu "stury:testkit/wasmutil"

// Freestanding zero-import WebAssembly runtime probe exercising `sql` (including `POWER`,
// `UNNEST`, `LATERAL`, joins, aggregates, dates) and cross-language `~jq`/`~jsonpath`/`~sql`
// embeds under both `tail-call` and `tail-call,simd128`. Returns 0 on pass or a non-zero code.
@(export)
run :: proc "c" () -> i32 {
	return wu.run_checks(
		check_power_and_clauses,
		check_unnest_and_join,
		check_cross_lang_embeds,
	)
}

@(private = "file")
Emit_Buf :: struct {
	h:   ^query.Heap,
	buf: [dynamic]u8,
	cnt: int,
}

@(private = "file")
emit_ndjson :: proc(data: rawptr, v: query.Value) -> bool {
	eb := (^Emit_Buf)(data)
	defer query.release(eb.h, v)
	if eb.cnt > 0 {
		append(&eb.buf, '\n')
	}
	if query.write_json(eb.h, &eb.buf, v) != .Ok {
		return false
	}
	eb.cnt += 1
	return true
}

@(private = "file")
eval_sql_expect :: proc(
	q: string,
	src: string,
	want: string,
	copts := sql.Compile_Options{},
	aux_name := "",
	aux_src := "",
) -> bool {
	prog, cerr := sql.compile(q, copts)
	defer query.destroy_compile_error(&cerr)
	if cerr.kind != .None {
		return false
	}
	defer sql.destroy_program(prog)

	h: query.Heap
	query.heap_init(&h, context.allocator)
	defer query.heap_destroy(&h)

	doc, berr := json.build(wu.bytes(src), .Json)
	if berr != nil {
		return false
	}
	root, dst := query.document_value(&h, doc, true)
	if dst != .Ok {
		return false
	}
	defer query.release(&h, root)

	aux_slice: []sql.Aux_Table
	aux_arr: [1]sql.Aux_Table
	aux_val := query.ABSENT
	defer query.release(&h, aux_val)
	if aux_name != "" {
		adoc, aerr := json.build(wu.bytes(aux_src), .Json)
		if aerr != nil {
			return false
		}
		av, ast := query.document_value(&h, adoc, true)
		if ast != .Ok {
			return false
		}
		aux_val = av
		aux_arr[0] = {name = aux_name, value = aux_val}
		aux_slice = aux_arr[:]
	}

	eb := Emit_Buf{h = &h, buf = make([dynamic]u8, 0, 128)}
	defer delete(eb.buf)

	run: sql.Run
	end := sql.run_init(&run, prog, &h, aux_slice)
	defer sql.run_destroy(&run)
	if end == .Done {
		end = sql.run_doc(&run, root, is_framed_row = false, emit = emit_ndjson, data = &eb)
		if end == .Done || (end == .Stopped && run.limit_reached) {
			end = sql.run_finish(&run, emit_ndjson, &eb)
		}
	}
	if end != .Done {
		return false
	}
	return wu.eq(eb.buf[:], want)
}

@(private = "file")
check_power_and_clauses :: proc() -> i32 {
	// Exercises `POWER` (Odin `core:math` pure transcendentals on freestanding Wasm), `GROUP BY`, `ORDER BY`, `DATE_TRUNC`.
	if !eval_sql_expect(
		`SELECT dept, SUM(v) AS s, POWER(2, 10) AS p FROM _ WHERE v > 0 GROUP BY dept ORDER BY dept`,
		`[{"dept":"b","v":3},{"dept":"a","v":10},{"dept":"b","v":2},{"dept":"a","v":-1}]`,
		"{\"dept\":\"a\",\"s\":10,\"p\":1024}\n{\"dept\":\"b\",\"s\":5,\"p\":1024}",
	) {
		return 10
	}
	if !eval_sql_expect(
		`SELECT DATE_TRUNC('day', ts) AS d, TO_TIMESTAMP(86400) AS epoch1 FROM _`,
		`[{"ts":"2024-02-29T15:30:45Z"}]`,
		`{"d":"2024-02-29T00:00:00Z","epoch1":"1970-01-02T00:00:00Z"}`,
	) {
		return 11
	}
	return 0
}

@(private = "file")
check_unnest_and_join :: proc() -> i32 {
	if !eval_sql_expect(
		`SELECT o.id, u.name, tag, ord FROM _ o LEFT JOIN users u ON o.uid = u.id, UNNEST(o.tags) WITH ORDINALITY AS t(tag, ord) ORDER BY o.id, ord`,
		`[{"id":1,"uid":10,"tags":["x","y"]},{"id":2,"uid":99,"tags":["z"]}]`,
		"{\"id\":1,\"name\":\"ada\",\"tag\":\"x\",\"ord\":1}\n{\"id\":1,\"name\":\"ada\",\"tag\":\"y\",\"ord\":2}\n{\"id\":2,\"name\":null,\"tag\":\"z\",\"ord\":1}",
		copts = {aux_names = {"users"}},
		aux_name = "users",
		aux_src = `[{"id":10,"name":"ada"}]`,
	) {
		return 20
	}
	return 0
}

@(private = "file")
check_cross_lang_embeds :: proc() -> i32 {
	reg: query.Embed_Registry
	reg.providers[.Sql] = sql.embed_provider()
	reg.providers[.Jq] = jq.embed_provider()
	reg.providers[.Jsonpath] = jsonpath.embed_provider()

	if !eval_sql_expect(
		`SELECT id, ~jq('.score * 2', o) AS dbl, ARRAY(~jsonpath('$.tags[*]', o)) AS tags FROM ~jq('.items[]') AS o ORDER BY id`,
		`{"items":[{"id":2,"score":5,"tags":["b"]},{"id":1,"score":10,"tags":["a"]}]}`,
		"{\"id\":1,\"dbl\":20,\"tags\":[\"a\"]}\n{\"id\":2,\"dbl\":10,\"tags\":[\"b\"]}",
		copts = {embed = &reg},
	) {
		return 30
	}
	if !eval_sql_expect(
		`SELECT ~jq('fma(0.1; 10; -1)') AS f, ~jq('pow(2; 10)') AS p, ~jq('0 | exp') AS e, ~jq('0 | sin') AS s, ~jq('0 | cos') AS c FROM _`,
		`[{}]`,
		`{"f":5.551115123125783e-17,"p":1024,"e":1,"s":0,"c":1}`,
		copts = {embed = &reg},
	) {
		return 31
	}
	if !eval_sql_expect(
		`SELECT ~jq('((1 | sin) * (1 | sin) + (1 | cos) * (1 | cos) - 1 | fabs) < 1e-15') AS pyth, ~jq('(((1 | exp) - 2.718281828459045) | fabs) < 1e-14') AS e1 FROM _`,
		`[{}]`,
		`{"pyth":true,"e1":true}`,
		copts = {embed = &reg},
	) {
		return 32
	}
	return 0
}
