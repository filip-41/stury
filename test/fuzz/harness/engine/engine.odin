package fuzz_engine

import "base:runtime"
import "core:c"
import "core:sync"
import fc "fuzz:harness/common"
import chk "fuzz:harness/fmtcheck"
import "stury:engine"
import "stury:formats/arrow"
import "stury:formats/cbor"
import "stury:formats/dotenv"
import "stury:formats/dsv"
import "stury:formats/hcl"
import "stury:formats/html"
import "stury:formats/ini"
import "stury:formats/json"
import "stury:formats/msgpack"
import "stury:formats/parquet"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"
import "stury:host"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import "stury:lib/ops/write"
import "stury:lib/query"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"

// Engine harness: Demand-driven partial scan/find vs full build+query parity (+ `check_filter_paths`),
// 1T-vs-4T parallel determinism (validate/build/records/json.unmarshal/parquet/arrow under ASan + TSan),
// and bounded `tape.Pieces` / framed records streaming invariance.

// ---- 1. Demand-Driven Partial Scan & Find vs Full Build + Query Parity ----

@(private = "file")
SCAN_SPECS :: [12]engine.Spec{
	json.Spec.Json,
	json.Spec.Jsonc,
	json.Spec.Json5,
	yaml.Spec.Yaml_1_2,
	toml.Spec.Toml_1_1,
	xml.Spec.Xml,
	dsv.Spec.Csv,
	cbor.Spec.Cbor,
	msgpack.Spec.Msgpack,
	hcl.Spec.Hcl,
	ini.Spec.Ini,
	dotenv.Spec.Dotenv,
}

@(export)
stury_fuzz_partial_scan :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "partial_scan", run_partial_scan)
}

@(private = "file")
run_partial_scan :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 3 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	mode_b, _ := fc.cursor_u8(cur)
	src := fc.cursor_rest(cur)
	if len(src) > 16384 {
		return
	}

	specs := SCAN_SPECS
	spec := specs[flags % u8(len(specs))]
	dups_list := [3]tape.Duplicates{.Default, .First, .Last}
	dups := dups_list[(mode_b >> 1) % 3]
	stop_early := (mode_b & 0x01) != 0
	opts := tape.Options{budget = fc.fuzz_budget(flags), dups = dups, scratch = alloc}
	read_opts := tape.Read_Options{stop_early = stop_early}

	// 1. Full build oracle.
	doc, berr := engine.build(src, spec, opts, alloc)
	if berr != nil {
		if !stop_early && fc.is_syntax_err(berr) {
			probe_steps := [1]tape.Step{tape.Name("id")}
			_, ferr := engine.find(src, probe_steps[:], spec, {}, opts, alloc)
			if ferr == nil {
				if verr := engine.validate(src, spec, opts, alloc); fc.is_syntax_err(verr) {
					fc.fuzz_abort("partial_scan(%v): find(stop_early=false) accepted input that validate refused (%v)", spec, verr)
				}
			}
		}
		return
	}
	defer tape.destroy(&doc)

	// 2. Harvest real paths from the built document + a guaranteed missing path.
	paths := make([dynamic]chk.Harvested_Path, 0, 8, alloc)
	defer delete(paths)
	keys := make([dynamic]string, 0, 8, alloc)
	defer {
		for k in keys { delete(k, alloc) }
		delete(keys)
	}
	chk.harvest_paths(&doc, &paths, &keys, alloc, include_root = false, max_keys = 4)
	pm := chk.Harvested_Path{len = 1}
	pm.steps[0] = tape.Name("__stury_fuzz_missing__")
	_, _ = append(&paths, pm)

	step_slices := make([][]tape.Step, len(paths), alloc)
	defer delete(step_slices, alloc)
	for &p, i in paths {
		step_slices[i] = p.steps[:p.len]
	}

	demand, derr := tape.demand_of(step_slices, allocator = alloc)
	if derr != nil {
		return
	}
	defer tape.destroy(&demand)

	// 3. `engine.scan` vs `build.query` on full `doc` MUST agree on answer count and values!
	sdoc, serr := engine.scan(src, &demand, spec, read_opts, opts, alloc)
	if serr != nil {
		if fc.is_syntax_err(serr) {
			fc.fuzz_abort("partial_scan(%v): scan rejected input that build accepted: %v", spec, serr)
		}
		return
	}
	defer tape.destroy(&sdoc)

	qdoc, qerr := build.query(tape.Reader{doc = &doc}, &demand, opts, alloc)
	if qerr != nil {
		return
	}
	defer tape.destroy(&qdoc)

	if sdoc.partial == nil || qdoc.partial == nil {
		fc.fuzz_abort("partial_scan(%v): missing partial metadata (scan=%v, query=%v)", spec, sdoc.partial != nil, qdoc.partial != nil)
	}
	sa := sdoc.partial.answers
	qa := qdoc.partial.answers
	if len(sa) != len(qa) {
		fc.fuzz_abort("partial_scan(%v, dups=%v, stop_early=%v): scan answers=%d != query answers=%d", spec, dups, stop_early, len(sa), len(qa))
	}
	for i in 0 ..< len(sa) {
		if sa[i].outcome != qa[i].outcome {
			fc.fuzz_abort("partial_scan(%v): answer[%d] outcome mismatch scan=%v != query=%v", spec, i, sa[i].outcome, qa[i].outcome)
		}
		if sa[i].outcome == .Found && int(sa[i].node) < len(sdoc.nodes) && int(qa[i].node) < len(qdoc.nodes) {
			if sdoc.nodes[sa[i].node].kind != qdoc.nodes[qa[i].node].kind {
				fc.fuzz_abort("partial_scan(%v): answer[%d] kind mismatch scan=%v != query=%v", spec, i, sdoc.nodes[sa[i].node].kind, qdoc.nodes[qa[i].node].kind)
			}
			sb, _, se := json.write(&sdoc, .Json, write.Options{node = sa[i].node}, alloc)
			qb, _, qe := json.write(&qdoc, .Json, write.Options{node = qa[i].node}, alloc)
			defer if se == nil { delete(sb, alloc) }
			defer if qe == nil { delete(qb, alloc) }
			if se == nil && qe == nil && string(sb) != string(qb) {
				fc.fuzz_abort("partial_scan(%v): answer[%d] value mismatch scan=%q != query=%q", spec, i, string(sb), string(qb))
			}
		}
	}

	// 4. Direct `engine.find` on first harvested path: verify outcome, kind, span bounds, and JSON value parity.
	ans, ferr := engine.find(src, step_slices[0], spec, read_opts, opts, alloc)
	if ferr != nil {
		if fc.is_syntax_err(ferr) {
			fc.fuzz_abort("partial_scan(%v): find rejected input that build accepted: %v", spec, ferr)
		}
		return
	}
	if len(qa) > 0 {
		q0 := qa[0]
		if ans.outcome != q0.outcome {
			fc.fuzz_abort("partial_scan(%v): find outcome=%v != query outcome=%v", spec, ans.outcome, q0.outcome)
		}
		if ans.outcome == .Found && int(q0.node) < len(qdoc.nodes) {
			if ans.kind != qdoc.nodes[q0.node].kind {
				fc.fuzz_abort("partial_scan(%v): find kind=%v != query kind=%v", spec, ans.kind, qdoc.nodes[q0.node].kind)
			}
			if ans.lo > ans.hi || ans.hi > u64(len(src)) {
				fc.fuzz_abort("partial_scan(%v): find span [%d, %d) out of bounds len=%d", spec, ans.lo, ans.hi, len(src))
			}
			// Value parity for JSON family where `find` returns raw JSON value slice.
			if jspec, is_json := spec.(json.Spec); is_json && ans.hi > ans.lo {
				if fdoc, fberr := json.build(src[ans.lo:ans.hi], jspec, {budget = fc.REVALIDATE_BUDGET, dups = dups, scratch = alloc}, alloc); fberr == nil {
					defer tape.destroy(&fdoc)
					fb, _, fe := json.write(&fdoc, .Json, write.Options{}, alloc)
					qb, _, qe := json.write(&qdoc, .Json, write.Options{node = q0.node}, alloc)
					defer if fe == nil { delete(fb, alloc) }
					defer if qe == nil { delete(qb, alloc) }
					if fe == nil && qe == nil && string(fb) != string(qb) {
						fc.fuzz_abort("partial_scan(%v): find value=%q != query value=%q", spec, string(fb), string(qb))
					}
				}
			}
		}
	}

	// 5. Static filter type-checker (`engine.check_filter_paths`) against schema inferred from `doc`.
	if (mode_b & 0x20) != 0 && len(paths) > 1 {
		inf: schema.Inferred
		defer schema.inferred_destroy(&inf)
		if schema.infer_document(&inf, &doc, tape.ROOT, alloc) == nil {
			if desc, iderr := schema.inferred(&inf, alloc); iderr == nil {
				defer rules.description_destroy(&desc)
				dpaths := make([]query.Demand_Path, len(step_slices), alloc)
				defer delete(dpaths, alloc)
				for s, i in step_slices {
					dpaths[i] = {steps = s}
				}
				if fc_res, fc_err := engine.check_filter_paths(dpaths, &desc, {}, alloc); fc_err == nil {
					engine.filter_check_result_destroy(&fc_res)
				}
			}
		}
	}
}

// ---- 2. 1T vs 4T Parallel Determinism (ASan + TSan) ----

@(private = "file")
g_pool_once: sync.Once
@(private = "file")
g_pool: host.Pool
@(private = "file")
g_pool_ok: bool

@(private = "file")
init_fuzz_pool :: proc() {
	context.allocator = runtime.heap_allocator()
	context.temp_allocator = runtime.heap_allocator()
	if host.pool_init(&g_pool, workers = 4) == nil {
		g_pool_ok = true
	}
}

@(private = "file")
PAR_SPECS :: [8]engine.Spec{
	json.Spec.Json,
	json.Spec.Jsonc,
	json.Spec.Json5,
	dsv.Spec.Csv,
	dsv.Spec.Tsv,
	xml.Spec.Xml,
	cbor.Spec.Cbor,
	msgpack.Spec.Msgpack,
}

@(private = "file")
Par_Row :: struct {
	id:   i64    `json:"id"`,
	name: string `json:"name"`,
	ok:   bool   `json:"ok"`,
}

@(export)
stury_fuzz_parallel :: proc "c" (ptr: [^]u8, n: c.size_t) {
	// Enable mutex-guarded `Fuzz_Allocator` ONLY for this multi-threaded target.
	fc.fuzz_dispatch(ptr, n, "parallel", run_parallel, thread_safe = true)
}

@(private = "file")
run_parallel :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 3 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	mode_b, _ := fc.cursor_u8(cur)
	raw := fc.cursor_rest(cur)
	if len(raw) == 0 || len(raw) > 32768 {
		return
	}

	sync.once_do(&g_pool_once, init_fuzz_pool)
	if !g_pool_ok {
		return
	}

	specs := PAR_SPECS
	fmt_idx := flags & 0x07
	spec := specs[fmt_idx]

	// Scale compact seeds past `tape.PARALLEL_FROM` (2x for binary formats where parallel requires >=2 workers)
	// so multi-threaded spine/seam, parallel unmarshal, binary parallel, and parallel record paths trigger.
	work_buf: [dynamic]u8
	defer delete(work_buf)
	src := raw
	if (mode_b & 0x01) != 0 && len(raw) >= 4 && len(raw) <= 2048 {
		target_sz := (2 * int(tape.PARALLEL_FROM) + 512) if fmt_idx >= 6 else (int(tape.PARALLEL_FROM) + 512)
		work_buf = make([dynamic]u8, 0, target_sz + len(raw) + 32, alloc)
		switch fmt_idx {
		case 0, 1, 2:
			if (mode_b & 0x02) != 0 {
				for len(work_buf) < target_sz {
					if _, aerr := append(&work_buf, ..raw); aerr != nil { break }
					if _, aerr := append(&work_buf, '\n'); aerr != nil { break }
				}
			} else {
				_, _ = append(&work_buf, '[')
				first := true
				for len(work_buf) < target_sz {
					if !first { _, _ = append(&work_buf, ',') }
					first = false
					if _, aerr := append(&work_buf, ..raw); aerr != nil { break }
				}
				_, _ = append(&work_buf, ']')
			}
			src = work_buf[:]
		case 3, 4:
			for len(work_buf) < target_sz {
				if _, aerr := append(&work_buf, ..raw); aerr != nil { break }
				if _, aerr := append(&work_buf, '\n'); aerr != nil { break }
			}
			src = work_buf[:]
		case 5:
			_, _ = append(&work_buf, ..transmute([]u8)string("<root>"))
			for len(work_buf) < target_sz {
				if _, aerr := append(&work_buf, ..raw); aerr != nil { break }
			}
			_, _ = append(&work_buf, ..transmute([]u8)string("</root>"))
			src = work_buf[:]
		case 6, 7:
			count := min(65535, (target_sz + len(raw) - 1) / len(raw))
			hdr := [3]u8{0x99 if fmt_idx == 6 else 0xDC, u8(count >> 8), u8(count & 0xFF)}
			_, _ = append(&work_buf, ..hdr[:])
			for _ in 0 ..< count {
				if _, aerr := append(&work_buf, ..raw); aerr != nil { break }
			}
			src = work_buf[:]
		}
	}

	budget := tape.Budget{
		depth     = 128,
		memory    = 16 * 1024 * 1024,
		expansion = 256 * 1024,
	}
	opts_1t := tape.Options{budget = budget, scratch = alloc}
	opts_4t := tape.Options{budget = budget, scratch = alloc, runner = &g_pool.runner}

	// Mode A: 1T vs 4T parallel JSON typed unmarshal (`json/parallel_unmarshal.odin`).
	if (mode_b & 0x08) != 0 && fmt_idx == 0 {
		r1, r4: []Par_Row
		defer {
			for row in r1 { delete(row.name, alloc) }
			delete(r1, alloc)
			for row in r4 { delete(row.name, alloc) }
			delete(r4, alloc)
		}
		e1 := json.unmarshal(src, &r1, .Json, {}, opts_1t, alloc)
		e4 := json.unmarshal(src, &r4, .Json, {}, opts_4t, alloc)
		if fc.syntax_mismatch(e1, e4) {
			fc.fuzz_abort("parallel json.unmarshal: 1T=%v != 4T=%v", e1, e4)
		}
		if e1 == nil && e4 == nil {
			if len(r1) != len(r4) {
				fc.fuzz_abort("parallel json.unmarshal: 1T len=%d != 4T len=%d", len(r1), len(r4))
			}
			for i in 0 ..< len(r1) {
				if r1[i].id != r4[i].id || r1[i].name != r4[i].name || r1[i].ok != r4[i].ok {
					fc.fuzz_abort("parallel json.unmarshal: row[%d] mismatch", i)
				}
			}
		}
		return
	}

	// Mode B: 1T vs 4T parallel Parquet & Arrow decode (`parallel_flat`/`parallel_nested`/`build_par`).
	if (mode_b & 0x10) != 0 && fmt_idx == 0 && len(src) <= 8192 {
		if jdoc, jerr := json.build(src, .Json, opts_1t, alloc); jerr == nil {
			defer tape.destroy(&jdoc)
			if (mode_b & 0x20) == 0 {
				if pq, _, werr := parquet.write(&jdoc, .Parquet, write.Options{}, {row_group_rows = 2}, alloc); werr == nil {
					defer delete(pq, alloc)
					d1, b1 := parquet.build(pq, .Parquet, opts_1t, alloc)
					d4, b4 := parquet.build(pq, .Parquet, opts_4t, alloc)
					defer if b1 == nil { tape.destroy(&d1) }
					defer if b4 == nil { tape.destroy(&d4) }
					if b1 == nil && b4 == nil {
						chk.check_roundtrip_diff(&d1, &d4, "parallel parquet(1T vs 4T)", alloc)
					}
				}
			} else {
				if arr, _, werr := arrow.write(&jdoc, .File, write.Options{}, {batch_rows = 2}, alloc); werr == nil {
					defer delete(arr, alloc)
					d1, b1 := arrow.build(arr, .File, opts_1t, alloc)
					d4, b4 := arrow.build(arr, .File, opts_4t, alloc)
					defer if b1 == nil { tape.destroy(&d1) }
					defer if b4 == nil { tape.destroy(&d4) }
					if b1 == nil && b4 == nil {
						chk.check_roundtrip_diff(&d1, &d4, "parallel arrow(1T vs 4T)", alloc)
					}
				}
			}
		}
		return
	}

	// Mode C: NDJSON / CSV framed records 1T vs 4T parity.
	if (mode_b & 0x02) != 0 && fmt_idx <= 4 {
		r1, e1 := engine.records_open(src, spec, .Lines, opts_1t, nil, alloc)
		r4, e4 := engine.records_open(src, spec, .Lines, opts_4t, nil, alloc)
		if fc.syntax_mismatch(e1, e4) {
			if e1 == nil { tape.destroy(r1) }
			if e4 == nil { tape.destroy(r4) }
			fc.fuzz_abort("parallel records_open(%v): 1T=%v != 4T=%v", spec, e1, e4)
		}
		if e1 == nil && e4 == nil {
			defer tape.destroy(r1)
			defer tape.destroy(r4)
			b1: [64]tape.Record
			b4: [64]tape.Record
			f1, f4 := 0, 0
			for iter := 0; iter < 128; iter += 1 {
				n1 := tape.records_validate(r1, b1[:], alloc)
				f1 += n1
				if n1 < len(b1) { break }
			}
			for iter := 0; iter < 128; iter += 1 {
				n4 := tape.records_validate(r4, b4[:], alloc)
				f4 += n4
				if n4 < len(b4) { break }
			}
			if fc.syntax_mismatch(r1.err, r4.err) {
				fc.fuzz_abort("parallel records(%v): 1T err=%v != 4T err=%v", spec, r1.err, r4.err)
			}
			if r1.err == nil && r4.err == nil && (r1.index != r4.index || f1 != f4) {
				fc.fuzz_abort("parallel records(%v): 1T(count=%d,faults=%d) != 4T(count=%d,faults=%d)", spec, r1.index, f1, r4.index, f4)
			}
		} else {
			if e1 == nil { tape.destroy(r1) }
			if e4 == nil { tape.destroy(r4) }
		}
		return
	}

	// Mode D: Single-document validate & build 1T vs 4T deterministic parity.
	v1 := engine.validate(src, spec, opts_1t, alloc)
	v4 := engine.validate(src, spec, opts_4t, alloc)
	if fc.syntax_mismatch(v1, v4) {
		fc.fuzz_abort("parallel validate(%v): 1T=%v != 4T=%v", spec, v1, v4)
	}
	// Skip build parity on clearly invalid syntax most of the time to keep throughput high.
	if v1 != nil && v4 != nil && (mode_b & 0x04) == 0 {
		return
	}

	d1, b1 := engine.build(src, spec, opts_1t, alloc)
	d4, b4 := engine.build(src, spec, opts_4t, alloc)
	defer if b1 == nil { tape.destroy(&d1) }
	defer if b4 == nil { tape.destroy(&d4) }
	if fc.syntax_mismatch(b1, b4) {
		fc.fuzz_abort("parallel build(%v): 1T=%v != 4T=%v", spec, b1, b4)
	}
	if b1 == nil && b4 == nil {
		chk.check_roundtrip_diff(&d1, &d4, "parallel(1T vs 4T)", alloc)
	}
}

// ---- 3. Streaming `tape.Pieces` Window Invariance & Framed Records ----

@(private = "file")
PIECE_SPECS :: [10]engine.Spec{
	json.Spec.Json,
	json.Spec.Jsonc,
	json.Spec.Json5,
	yaml.Spec.Yaml_1_2,
	toml.Spec.Toml_1_1,
	xml.Spec.Xml,
	html.Spec.Html,
	dsv.Spec.Csv,
	cbor.Spec.Cbor,
	msgpack.Spec.Msgpack,
}

@(private = "file")
run_in_pieces :: proc(
	src: []u8,
	spec: engine.Spec,
	step: int,
	base_opts: tape.Options,
	do_build: bool,
	alloc: runtime.Allocator,
) -> (doc: tape.Document, err: tape.Error) {
	p := tape.Pieces{allocator = alloc}
	defer tape.destroy(&p)
	opts := base_opts
	opts.pieces = &p
	pos := 0
	for iters := 0; iters < 256; iters += 1 {
		hi := min(pos + step, len(src))
		p.last = hi == len(src)
		p.from = p.keep
		if int(p.keep) > hi {
			fc.fuzz_abort("streaming(%v, build=%v): pieces.keep=%d > window hi=%d", spec, do_build, p.keep, hi)
		}
		if do_build {
			doc, err = engine.build(src[p.keep:hi], spec, opts, alloc)
		} else {
			err = engine.validate(src[p.keep:hi], spec, opts, alloc)
		}
		if p.last && err == nil && p.more {
			if do_build { tape.destroy(&doc) }
			fc.fuzz_abort("streaming(%v, build=%v): p.more=true after p.last=true with err=nil", spec, do_build)
		}
		if err != nil || !p.more || p.last {
			return doc, err
		}
		if do_build {
			tape.destroy(&doc)
			doc = {}
		}
		pos = hi
	}
	return doc, err
}

@(export)
stury_fuzz_streaming :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "streaming", run_streaming)
}

@(private = "file")
run_streaming :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 3 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	step_b, _ := fc.cursor_u8(cur)
	src := fc.cursor_rest(cur)
	if len(src) > 16384 {
		return
	}

	// Mode 1: Framed records (`Lines`, `Seq`, `Concatenated`, `Elements`, `Members`) + quarantine + span validation.
	if (flags & 0x80) != 0 {
		framings := [5]tape.Framing{.Lines, .Seq, .Concatenated, .Elements, .Members}
		fr := framings[(step_b >> 2) % 5]
		rspec := engine.Spec(json.Spec.Json)
		switch flags & 0x07 {
		case 1: rspec = dsv.Spec.Csv; fr = .Lines
		case 2: rspec = cbor.Spec.Cbor; fr = .Concatenated
		case 3: rspec = yaml.Spec.Yaml_1_2; fr = .Concatenated
		case 4: rspec = msgpack.Spec.Msgpack; fr = .Concatenated
		case 5: rspec = toml.Spec.Toml_1_1; fr = .Members
		case 6: rspec = xml.Spec.Xml; fr = .Elements
		}
		opts := tape.Options{budget = fc.fuzz_budget(flags), scratch = alloc}
		recs, rerr := engine.records_open(src, rspec, fr, opts, nil, alloc)
		if rerr != nil {
			return
		}
		defer tape.destroy(recs)

		quar: [dynamic]tape.Bad_Record
		quar.allocator = alloc
		defer delete(quar)
		if (step_b & 0x01) != 0 {
			recs.quarantine = &quar
		}
		if (step_b & 0x02) != 0 {
			recs.max_bytes = 256
		}

		reopts := tape.Options{budget = fc.REVALIDATE_BUDGET, scratch = alloc}
		_, is_json := rspec.(json.Spec)
		out_buf: [16]tape.Record
		if (step_b & 0x04) != 0 {
			// `records_scan` emits every record (valid & faulting); check valid JSON spans standalone.
			// Returned `out_docs` live in `recs.block` (freed by `tape.destroy(recs)`).
			dem, derr := tape.demand_of({{}}, {.Whole}, allocator = alloc)
			if derr != nil {
				return
			}
			defer tape.destroy_demand(&dem)
			out_docs: [16]tape.Document
			for iter := 0; iter < 8; iter += 1 {
				n := tape.records_scan(recs, &dem, out_buf[:], out_docs[:], {}, alloc)
				for i in 0 ..< n {
					rec := out_buf[i]
					if rec.lo > rec.hi || rec.hi > u64(len(src)) {
						fc.fuzz_abort("streaming records_scan(%v): invalid span [%d, %d) > len=%d", rspec, rec.lo, rec.hi, len(src))
					}
					if is_json && rec.err == nil && (fr == .Lines || fr == .Seq) && rec.hi > rec.lo {
						span := src[rec.lo:rec.hi]
						if fr == .Seq && len(span) > 0 && span[0] == 0x1E {
							span = span[1:]
						}
						if rv := json.validate(span, .Json, reopts, alloc); fc.is_syntax_err(rv) {
							fc.fuzz_abort("streaming records_scan(%v, %v): emitted invalid JSON record span: %v", rspec, fr, rv)
						}
					}
				}
				if n < len(out_buf) { break }
			}
		} else {
			// `records_validate` reports only faulting records; verify reported JSON `.Lines` faults also fail standalone.
			for iter := 0; iter < 16; iter += 1 {
				n := tape.records_validate(recs, out_buf[:], alloc)
				for i in 0 ..< n {
					rec := out_buf[i]
					if rec.lo > rec.hi || rec.hi > u64(len(src)) {
						fc.fuzz_abort("streaming records(%v): invalid span [%d, %d) > len=%d", rspec, rec.lo, rec.hi, len(src))
					}
					if is_json && fr == .Lines && recs.max_bytes == 0 && fc.is_syntax_err(rec.err) && rec.hi > rec.lo {
						if rv := json.validate(src[rec.lo:rec.hi], .Json, reopts, alloc); rv == nil {
							fc.fuzz_abort("streaming records_validate(%v): reported fault on valid JSON line", rspec)
						}
					}
				}
				if n < len(out_buf) { break }
			}
		}
		for br in quar {
			if br.lo > br.hi || br.hi > u64(len(src)) {
				fc.fuzz_abort("streaming quarantine(%v): invalid span [%d, %d) > len=%d", rspec, br.lo, br.hi, len(src))
			}
		}
		return
	}

	// Mode 0: `tape.Pieces` window invariance vs whole-buffer validate & build (bounded to avoid O(N^2)).
	if len(src) > 4096 {
		src = src[:4096]
	}
	specs := PIECE_SPECS
	spec := specs[flags % u8(len(specs))]
	step := max(1 + int(step_b & 0x1F), len(src) / 64)
	opts := tape.Options{budget = fc.fuzz_budget(flags), scratch = alloc}

	v_whole := engine.validate(src, spec, opts, alloc)
	_, v_piece := run_in_pieces(src, spec, step, opts, false, alloc)
	if fc.syntax_mismatch(v_whole, v_piece) {
		fc.fuzz_abort("streaming validate(%v, step=%d): whole=%v != pieces=%v", spec, step, v_whole, v_piece)
	}
	if v_whole != nil && v_piece != nil && (step_b & 0x80) == 0 {
		return
	}

	d_whole, bw := engine.build(src, spec, opts, alloc)
	d_piece, bp := run_in_pieces(src, spec, step, opts, true, alloc)
	defer if bw == nil { tape.destroy(&d_whole) }
	defer if bp == nil { tape.destroy(&d_piece) }

	if fc.syntax_mismatch(bw, bp) {
		fc.fuzz_abort("streaming build(%v, step=%d): whole=%v != pieces=%v", spec, step, bw, bp)
	}
	if bw == nil && bp == nil {
		chk.check_roundtrip_diff(&d_whole, &d_piece, "streaming(whole vs pieces)", alloc)
	}
}
