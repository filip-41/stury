package fuzz_query

import "base:runtime"
import "core:bytes"
import "core:c"
import fc "fuzz:harness/common"
import chk "fuzz:harness/fmtcheck"
import "stury:engine"
import "stury:formats/arrow"
import "stury:formats/cbor"
import "stury:formats/dsv"
import "stury:formats/html"
import "stury:formats/json"
import "stury:formats/parquet"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"
import "stury:lang/jq"
import "stury:lang/sql"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/query"
import "stury:stury"

// Multi-format query languages (`jq`, `sql`) with:
// - cross-language `~embeds(...)`
// - unlocked fast-path & projection-direct execution (`steps=0, memory=0`) + fast-vs-whole differential oracle
// - multi-table `Aux_Source` joins (`t2`)
// - framed streaming modes (`.Single`, `.Lines`, `.Elements`)
// - columnar SQL inputs (Parquet & Arrow IPC)

@(private = "file")
Query_Emit_Ctx :: struct {
	count:     int,
	cap_limit: int,
	alloc:     runtime.Allocator,
	label:     string,
	stream:    [dynamic]u8,
	record:    bool,
	hit_cap:   bool,
}

@(private = "file")
emit_validate_json :: proc(ctx: rawptr, json_bytes: []u8) -> bool {
	c_ctx := (^Query_Emit_Ctx)(ctx)
	c_ctx.count += 1
	if len(json_bytes) == 0 {
		fc.fuzz_abort("%s: emitted 0-byte JSON value", c_ctx.label)
	}
	if len(json_bytes) <= 8192 {
		chk.check_json_valid(json_bytes, c_ctx.label, c_ctx.alloc)
	}
	if c_ctx.record && len(c_ctx.stream) + len(json_bytes) + 1 <= 65536 {
		_, _ = append(&c_ctx.stream, ..json_bytes)
		_, _ = append(&c_ctx.stream, '\n')
	}
	if c_ctx.count >= c_ctx.cap_limit {
		c_ctx.hit_cap = true
		return false
	}
	return true
}

@(private = "file")
JQ_SPECS :: [7]engine.Spec{
	json.Spec.Json,
	yaml.Spec.Yaml_1_2,
	toml.Spec.Toml_1_1,
	xml.Spec.Xml,
	dsv.Spec.Csv,
	cbor.Spec.Cbor,
	html.Spec.Html,
}

@(private = "file")
pick_framing :: proc(flags: u8, spec: engine.Spec) -> engine.Framing {
	if _, is_json := spec.(json.Spec); is_json {
		switch (flags >> 3) & 0x03 {
		case 1: return .Lines
		case 2: return .Elements
		}
	}
	return .Single
}

// ---- jq (with cross-language embeds, fast-vs-whole differential, and Aux_Source joins) ----

@(export)
stury_fuzz_jq :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "jq", run_jq, max_bytes = 32 * 1024 * 1024)
}

@(private = "file")
run_jq :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 3 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	specs := JQ_SPECS
	spec_idx := flags % u8(len(specs))
	spec := specs[spec_idx]

	has_aux := (flags & 0x20) != 0 && spec_idx != 5
	filt_b, src, aux_b: []u8
	if has_aux {
		filt_b, src, aux_b = fc.cursor_split_3(cur)
	} else if spec_idx == 5 {
		filt_b, src = fc.cursor_split_len(cur)
	} else {
		filt_b, src = fc.cursor_split_nul(cur)
	}
	if len(filt_b) > 2048 || len(src) > 16384 || len(aux_b) > 8192 {
		return
	}

	prog, errs := stury.jq_compile(string(filt_b), jq.Compile_Options{}, alloc)
	defer stury.jq_destroy(prog)
	if len(errs) > 0 || prog == nil {
		return
	}

	tiny_budget := (flags & 0x80) != 0 && (len(src) & 0x07) == 7
	budget := fc.fuzz_budget(0xF0 | (flags & 0x0F) if tiny_budget else 0, query_mode = true)
	framing := pick_framing(flags, spec)
	want_paths := (flags & 0x40) != 0

	aux_arr: [1]engine.Aux_Source
	aux_slice: []engine.Aux_Source
	if has_aux && len(aux_b) > 0 {
		aux_arr[0] = engine.Aux_Source{
			name = "t2",
			src  = aux_b,
			spec = json.Spec.Json,
			opts = tape.Options{budget = budget, scratch = alloc},
		}
		aux_slice = aux_arr[:]
	}

	// 1. Budgeted serial/whole run (`steps > 0, memory > 0`).
	ctx_whole := Query_Emit_Ctx{
		cap_limit = 16,
		alloc     = alloc,
		label     = "jq",
		stream    = make([dynamic]u8, 0, 256, alloc),
		record    = len(src) <= 4096 && !has_aux && !want_paths,
	}
	defer delete(ctx_whole.stream)

	ropts_whole := stury.Query_Options{
		want_paths = want_paths,
		read       = tape.Options{budget = budget, scratch = alloc},
		budget     = budget,
		framing    = framing,
		aux        = aux_slice,
	}
	res_whole := stury.jq_run(prog, src, spec, emit_validate_json, &ctx_whole, ropts_whole, alloc)
	defer stury.query_result_destroy(&res_whole)

	// 2. Unlocked fast-path / projection-direct run (`steps = 0, memory = 0`) + differential check!
	// Only run when whole run finished cleanly without hitting cap/budget (protects against infinite loops).
	if len(src) <= 4096 && !has_aux && !want_paths && res_whole.err == .None && !ctx_whole.hit_cap {
		ctx_fast := Query_Emit_Ctx{
			cap_limit = 16,
			alloc     = alloc,
			label     = "jq(fast)",
			stream    = make([dynamic]u8, 0, 256, alloc),
			record    = true,
		}
		defer delete(ctx_fast.stream)

		ropts_fast := stury.Query_Options{
			read    = tape.Options{budget = {depth = 64}, scratch = alloc},
			budget  = {depth = 64},
			framing = framing,
		}
		res_fast := stury.jq_run(prog, src, spec, emit_validate_json, &ctx_fast, ropts_fast, alloc)
		defer stury.query_result_destroy(&res_fast)
		if res_fast.err == .None && !ctx_fast.hit_cap && !bytes.equal(ctx_whole.stream[:], ctx_fast.stream[:]) {
			fc.fuzz_abort(
				"jq(%v, framing=%v): fast-path vs serial-whole mismatch (fast=%d vs whole=%d bytes)",
				spec, framing, len(ctx_fast.stream), len(ctx_whole.stream),
			)
		}
	}
}

// ---- SQL (with cross-language embeds, fast-vs-whole differential, columnar inputs, and Aux_Source joins) ----

@(export)
stury_fuzz_sql :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "sql", run_sql, max_bytes = 32 * 1024 * 1024)
}

@(private = "file")
run_sql :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 3 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	has_aux := (flags & 0x20) != 0
	sql_b, src, aux_b: []u8
	if has_aux {
		sql_b, src, aux_b = fc.cursor_split_3(cur)
	} else {
		sql_b, src = fc.cursor_split_nul(cur)
	}
	if len(sql_b) > 2048 || len(src) > 16384 || len(aux_b) > 8192 {
		return
	}

	prog, cerr := stury.sql_compile(string(sql_b), sql.Compile_Options{
		permissive = (flags & 0x10) != 0,
	}, alloc)
	if cerr.kind != .None || prog == nil {
		query.destroy_compile_error(&cerr)
		if prog != nil {
			sql.destroy_program(prog)
		}
		return
	}
	defer sql.destroy_program(prog)

	tiny_budget := (flags & 0x80) != 0 && (len(src) & 0x07) == 7
	budget := fc.fuzz_budget(0xF0 | (flags & 0x0F) if tiny_budget else 0, query_mode = true)
	specs := [6]engine.Spec{
		json.Spec.Json,
		dsv.Spec.Csv,
		yaml.Spec.Yaml_1_2,
		toml.Spec.Toml_1_1,
		parquet.Spec.Parquet,
		arrow.Spec.File,
	}
	spec_idx := flags % 6
	spec := specs[spec_idx]

	// For Parquet/Arrow slots, if `src` is valid JSON, encode it on-the-fly so SQL columnar
	// fast paths (`exec_parallel_columnar`, `column_agg`, Parquet stats pushdown) actually run!
	eff_src := src
	encoded_col: []u8
	defer if encoded_col != nil { delete(encoded_col, alloc) }
	if spec_idx == 4 || spec_idx == 5 {
		if jdoc, jerr := json.build(src, .Json, {budget = budget, scratch = alloc}, alloc); jerr == nil {
			defer tape.destroy(&jdoc)
			if spec_idx == 4 {
				if out, _, werr := parquet.write(&jdoc, .Parquet, write.Options{}, {}, alloc); werr == nil {
					encoded_col = out
					eff_src = out
				}
			} else {
				if out, _, werr := arrow.write(&jdoc, .File, write.Options{}, {}, alloc); werr == nil {
					encoded_col = out
					eff_src = out
				}
			}
		}
	}

	aux_arr: [1]engine.Aux_Source
	aux_slice: []engine.Aux_Source
	if has_aux && len(aux_b) > 0 {
		aux_arr[0] = engine.Aux_Source{
			name = "t2",
			src  = aux_b,
			spec = json.Spec.Json if (flags & 0x08) == 0 else dsv.Spec.Csv,
			opts = tape.Options{budget = budget, scratch = alloc},
		}
		aux_slice = aux_arr[:]
	}

	want_paths := (flags & 0x40) != 0
	framing := pick_framing(flags, spec)

	// 1. Budgeted serial/whole run.
	ctx_whole := Query_Emit_Ctx{
		cap_limit = 16,
		alloc     = alloc,
		label     = "sql",
		stream    = make([dynamic]u8, 0, 256, alloc),
		record    = len(eff_src) <= 8192 && !has_aux && !want_paths,
	}
	defer delete(ctx_whole.stream)

	ropts_whole := stury.Query_Options{
		want_paths = want_paths,
		read       = tape.Options{budget = budget, scratch = alloc},
		budget     = budget,
		framing    = framing,
		aux        = aux_slice,
	}
	res_whole := stury.sql_eval(prog, eff_src, spec, emit_validate_json, &ctx_whole, ropts_whole, alloc)
	defer stury.query_result_destroy(&res_whole)

	// 2. Unlocked fast-path / columnar-agg / DSV-fast run (`steps = 0, memory = 0`) + differential oracle!
	if len(eff_src) <= 8192 && !has_aux && !want_paths && res_whole.err == .None && !ctx_whole.hit_cap {
		ctx_fast := Query_Emit_Ctx{
			cap_limit = 16,
			alloc     = alloc,
			label     = "sql(fast)",
			stream    = make([dynamic]u8, 0, 256, alloc),
			record    = true,
		}
		defer delete(ctx_fast.stream)

		ropts_fast := stury.Query_Options{
			read    = tape.Options{budget = {depth = 64}, scratch = alloc},
			budget  = {depth = 64},
			framing = framing,
		}
		res_fast := stury.sql_eval(prog, eff_src, spec, emit_validate_json, &ctx_fast, ropts_fast, alloc)
		defer stury.query_result_destroy(&res_fast)
		if res_fast.err == .None && !ctx_fast.hit_cap && !bytes.equal(ctx_whole.stream[:], ctx_fast.stream[:]) {
			fc.fuzz_abort(
				"sql(%v, framing=%v): fast-path vs serial-whole mismatch (fast=%d vs whole=%d bytes)",
				spec, framing, len(ctx_fast.stream), len(ctx_whole.stream),
			)
		}
	}
}
