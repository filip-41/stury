package fuzz_typed

import "base:runtime"
import "core:c"
import "core:math"
import "core:sync"
import fc "fuzz:harness/common"
import "stury:formats/cbor"
import "stury:formats/dotenv"
import "stury:formats/dsv"
import "stury:formats/hcl"
import "stury:formats/html"
import "stury:formats/ini"
import "stury:formats/json"
import "stury:formats/msgpack"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import "stury:lib/ops/typed"
import "stury:lib/ops/write"
import "stury:lib/schema/model"

// Engine-free, schema-compiler-free harness:
// - Typed reflection (`unmarshal`/`marshal`) across 11 formats (JSON, YAML, TOML, CBOR, MsgPack,
//   XML, HTML, CSV, HCL, INI, Dotenv) with fixed arrays, `typed.Raw`, and `refuse_unknown` toggle.
// - `lib/schema/model` (compiled once via `sync.Once`): streaming `load` vs `load_document` parity,
//   direct `dump` + `dump_document` (with `redact`/`exclude_none`/`check`) + full value equality,
//   tagged unions, chunked `json.partial_feed` (`Partial_Stream`), `json.load_partial`, and `model.patch_document`.

@(private = "file")
Fuzz_Mode :: enum {
	Alpha,
	Beta,
	Gamma,
}

@(private = "file")
Fuzz_Child :: struct {
	key:   string `json:"key"`,
	count: i64    `json:"count"`,
	ok:    bool   `json:"ok"`,
}

@(private = "file")
Fuzz_Record :: struct {
	id:     i64            `json:"id"`,
	uid:    u64            `json:"uid"`,
	score:  f64            `json:"score"`,
	name:   string         `json:"name"`,
	active: bool           `json:"active"`,
	mode:   Fuzz_Mode      `json:"mode"`,
	pair:   [2]i64         `json:"pair"`,
	opt:    Maybe(i64)     `json:"opt"`,
	tags:   []string       `json:"tags"`,
	child:  Fuzz_Child     `json:"child"`,
	meta:   map[string]i64 `json:"meta"`,
}

@(private = "file")
Fuzz_Flat_Row :: struct {
	id:     i64    `json:"id"`,
	name:   string `json:"name"`,
	active: bool   `json:"active"`,
}

@(private = "file")
Fuzz_Union_A :: struct {
	n: i64 `stury:"n"`,
}

@(private = "file")
Fuzz_Union_B :: struct {
	s: string `stury:"s,len <=32"`,
}

@(private = "file")
Fuzz_Payload :: union {
	Fuzz_Union_A,
	Fuzz_Union_B,
}

@(private = "file")
Fuzz_Model_Record :: struct {
	id:     i64            `stury:"id,>=0,<=100000"`,
	name:   string         `stury:"name,len 1..=64"`,
	secret: string         `stury:"secret,optional,secret"`,
	active: bool           `stury:"active,optional"`,
	email:  string         `stury:"email,optional,format=email"`,
	opt:    Maybe(i64)     `stury:"opt,optional"`,
	tags:   []string       `stury:"tags,optional,unique,len <=8"`,
	child:  Fuzz_Child     `stury:"child,optional"`,
	meta:   map[string]i64 `stury:"meta,optional"`,
	body:   Fuzz_Payload   `stury:"body,optional"`,
	set:    model.Fields_Set,
}

@(private = "file")
destroy_tags_meta :: proc(tags: []string, child_key: string, meta: map[string]i64, alloc: runtime.Allocator) {
	for t in tags { delete(t, alloc) }
	delete(tags, alloc)
	delete(child_key, alloc)
	for k in meta { delete(k, alloc) }
	delete(meta)
}

@(private = "file")
destroy_fuzz_record :: proc(r: ^Fuzz_Record, alloc: runtime.Allocator) {
	delete(r.name, alloc)
	destroy_tags_meta(r.tags, r.child.key, r.meta, alloc)
	r^ = {}
}

@(private = "file")
destroy_fuzz_model_record :: proc(r: ^Fuzz_Model_Record, alloc: runtime.Allocator) {
	delete(r.name, alloc)
	delete(r.secret, alloc)
	delete(r.email, alloc)
	destroy_tags_meta(r.tags, r.child.key, r.meta, alloc)
	if b, ok := r.body.(Fuzz_Union_B); ok {
		delete(b.s, alloc)
	}
	model.destroy(&r.set, alloc)
	r^ = {}
}

@(private = "file")
f64_equiv :: proc "contextless" (a, b: f64) -> bool {
	return (math.is_nan(a) && math.is_nan(b)) || a == b
}

@(private = "file")
maybe_i64_eq :: proc "contextless" (a, b: Maybe(i64)) -> bool {
	av, aok := a.?
	bv, bok := b.?
	return aok == bok && (!aok || av == bv)
}

@(private = "file")
tags_meta_eq :: proc(ta, tb: []string, ca, cb: Fuzz_Child, ma, mb: map[string]i64) -> bool {
	if ca.key != cb.key || ca.count != cb.count || ca.ok != cb.ok || len(ta) != len(tb) || len(ma) != len(mb) {
		return false
	}
	for i in 0 ..< len(ta) {
		if ta[i] != tb[i] { return false }
	}
	for k, v in ma {
		bv, ok := mb[k]
		if !ok || bv != v { return false }
	}
	return true
}

@(private = "file")
records_equal :: proc(a, b: ^Fuzz_Record) -> bool {
	if a.id != b.id || a.uid != b.uid || !f64_equiv(a.score, b.score) ||
		a.name != b.name || a.active != b.active || a.mode != b.mode ||
		a.pair != b.pair || !maybe_i64_eq(a.opt, b.opt) {
		return false
	}
	return tags_meta_eq(a.tags, b.tags, a.child, b.child, a.meta, b.meta)
}

@(private = "file")
model_records_equal :: proc(a, b: ^Fuzz_Model_Record) -> bool {
	if a.id != b.id || a.name != b.name || a.secret != b.secret ||
		a.active != b.active || a.email != b.email || !maybe_i64_eq(a.opt, b.opt) {
		return false
	}
	switch va in a.body {
	case nil:
		if b.body != nil { return false }
	case Fuzz_Union_A:
		vb, ok := b.body.(Fuzz_Union_A)
		if !ok || va.n != vb.n { return false }
	case Fuzz_Union_B:
		vb, ok := b.body.(Fuzz_Union_B)
		if !ok || va.s != vb.s { return false }
	}
	return tags_meta_eq(a.tags, b.tags, a.child, b.child, a.meta, b.meta)
}

// Compile `Fuzz_Model_Record` once on the heap so we don't re-run reflection + tag regex compilation per iteration.
@(private = "file")
g_model_once: sync.Once
@(private = "file")
g_model_reg: model.Registry
@(private = "file")
g_model: model.Model(Fuzz_Model_Record)
@(private = "file")
g_model_ok: bool

@(private = "file")
init_global_model :: proc() {
	ha := runtime.heap_allocator()
	context.allocator = ha
	context.temp_allocator = ha
	_ = model.register(&g_model_reg, model.Naming{union_tag = "kind"})
	m, cerr := model.compile(&g_model_reg, Fuzz_Model_Record, "stury", ha)
	if cerr == nil {
		g_model = m
		g_model_ok = true
	} else {
		model.error_destroy(cerr, ha)
	}
}

@(private = "file")
check_typed_roundtrip :: proc(
	src: []u8,
	fmt_id: u8,
	uopts: typed.Unmarshal_Options,
	opts, reopts: tape.Options,
	alloc: runtime.Allocator,
) {
	rec: Fuzz_Record
	defer destroy_fuzz_record(&rec, alloc)

	uerr: tape.Error
	switch fmt_id {
	case 0: uerr = json.unmarshal(src, &rec, .Json, uopts, opts, alloc)
	case 1: uerr = yaml.unmarshal(src, &rec, .Yaml_1_2, uopts, opts, alloc)
	case 2: uerr = toml.unmarshal(src, &rec, .Toml_1_1, uopts, opts, alloc)
	case 3: uerr = cbor.unmarshal(src, &rec, .Cbor, uopts, opts, alloc)
	case 4: uerr = msgpack.unmarshal(src, &rec, .Msgpack, uopts, opts, alloc)
	case 5: uerr = xml.unmarshal(src, &rec, .Xml, uopts, opts, alloc)
	case 6: uerr = html.unmarshal(src, &rec, .Html, uopts, opts, alloc)
	case 7: uerr = hcl.unmarshal(src, &rec, .Hcl, uopts, opts, alloc)
	}
	if uerr != nil {
		return
	}

	out: []u8
	merr: write.Error
	switch fmt_id {
	case 0: out, merr = json.marshal(&rec, write.Options{}, nil, alloc)
	case 1: out, merr = yaml.marshal(&rec, .Yaml_1_2, write.Options{}, nil, alloc)
	case 2: out, merr = toml.marshal(&rec, .Toml_1_1, write.Options{}, nil, alloc)
	case 3: out, merr = cbor.marshal(&rec, .Cbor, write.Options{}, nil, alloc)
	case 4: out, merr = msgpack.marshal(&rec, .Msgpack, write.Options{}, nil, alloc)
	case 5: out, merr = xml.marshal(&rec, .Xml, write.Options{}, nil, alloc)
	case 6: out, merr = html.marshal(&rec, .Html, write.Options{}, nil, alloc)
	case 7: out, merr = hcl.marshal(&rec, .Hcl, write.Options{}, nil, alloc)
	}
	if merr != nil {
		return
	}
	defer delete(out, alloc)

	rv: tape.Error
	switch fmt_id {
	case 0: rv = json.validate(out, .Json, reopts, alloc)
	case 1: rv = yaml.validate(out, .Yaml_1_2, reopts, alloc)
	case 2: rv = toml.validate(out, .Toml_1_1, reopts, alloc)
	case 3: rv = cbor.validate(out, .Cbor, reopts, alloc)
	case 4: rv = msgpack.validate(out, .Msgpack, reopts, alloc)
	case 5: rv = xml.validate(out, .Xml, reopts, alloc)
	case 6: rv = nil // HTML recovery
	case 7: rv = hcl.validate(out, .Hcl, reopts, alloc)
	}
	if fc.is_syntax_err(rv) {
		fc.fuzz_abort("typed_model(fmt=%d): marshaled invalid syntax: %v", fmt_id, rv)
	}

	// Exact round-trip value equality on structured formats (JSON/YAML/TOML/CBOR/MsgPack).
	if fmt_id <= 4 {
		rec2: Fuzz_Record
		defer destroy_fuzz_record(&rec2, alloc)
		uerr2: tape.Error
		switch fmt_id {
		case 0: uerr2 = json.unmarshal(out, &rec2, .Json, {}, reopts, alloc)
		case 1: uerr2 = yaml.unmarshal(out, &rec2, .Yaml_1_2, {}, reopts, alloc)
		case 2: uerr2 = toml.unmarshal(out, &rec2, .Toml_1_1, {}, reopts, alloc)
		case 3: uerr2 = cbor.unmarshal(out, &rec2, .Cbor, {}, reopts, alloc)
		case 4: uerr2 = msgpack.unmarshal(out, &rec2, .Msgpack, {}, reopts, alloc)
		}
		if uerr2 != nil {
			if fc.is_syntax_err(uerr2) {
				fc.fuzz_abort("typed_model(fmt=%d): re-unmarshal failed: %v", fmt_id, uerr2)
			}
		} else if !records_equal(&rec, &rec2) {
			fc.fuzz_abort("typed_model(fmt=%d): marshal -> unmarshal value mismatch", fmt_id)
		}
	}
}

@(private = "file")
check_model_deep :: proc(src: []u8, flags: u8, opts, reopts: tape.Options, alloc: runtime.Allocator) {
	sync.once_do(&g_model_once, init_global_model)
	if !g_model_ok {
		return
	}

	lopts := model.Load_Opts{budget = opts.budget, scratch = alloc}
	m_fmt := (flags >> 4) & 0x03 // 0=json, 1=yaml, 2=cbor, 3=json partial_stream

	// 1. Chunked `json.partial_feed` (`Partial_Stream`) + one-shot `json.load_partial`.
	if m_fmt == 3 {
		p_one: Fuzz_Model_Record
		defer destroy_fuzz_model_record(&p_one, alloc)
		r_one := json.load_partial(&g_model, src, &p_one, .Json, nil, lopts, alloc)
		model.destroy(&r_one.complete, alloc)
		if r_one.err != nil {
			model.error_destroy(r_one.err, alloc)
		}

		p_st: Fuzz_Model_Record
		defer destroy_fuzz_model_record(&p_st, alloc)
		st: model.Partial_Stream(Fuzz_Model_Record)
		if ierr := model.partial_init(&st, &g_model, &p_st, nil, lopts, alloc); ierr != nil {
			model.error_destroy(ierr, alloc)
			return
		}
		defer model.partial_destroy(&st)
		step := max(1 + int(flags & 0x0F) * 2, len(src) / 32)
		keep := 0
		for hi := min(step, len(src)); ; hi = min(hi + step, len(src)) {
			last := hi >= len(src)
			res := json.partial_feed(&st, src[keep:hi], u64(keep), last, .Json)
			if res.err != nil {
				model.error_destroy(res.err, alloc)
			}
			if res.status == .Error || res.status == .Complete || last {
				break
			}
			if int(st.core.pieces.keep) > keep && int(st.core.pieces.keep) <= hi {
				keep = int(st.core.pieces.keep)
			}
		}
		return
	}

	// 2. Streaming `load` vs `load_document` parity across JSON, YAML, CBOR!
	mrec_stream: Fuzz_Model_Record
	defer destroy_fuzz_model_record(&mrec_stream, alloc)
	serr: model.Error
	switch m_fmt {
	case 0: serr = json.load(&g_model, src, &mrec_stream, .Json, nil, lopts, alloc)
	case 1: serr = yaml.load(&g_model, src, &mrec_stream, .Yaml_1_2, nil, lopts, alloc)
	case 2: serr = cbor.load(&g_model, src, &mrec_stream, .Cbor, nil, lopts, alloc)
	}
	if serr != nil {
		model.error_destroy(serr, alloc)
		return
	}

	// Compare streaming load against document load when build succeeds.
	doc: tape.Document
	berr: tape.Error
	switch m_fmt {
	case 0: doc, berr = json.build(src, .Json, opts, alloc)
	case 1: doc, berr = yaml.build(src, .Yaml_1_2, opts, alloc)
	case 2: doc, berr = cbor.build(src, .Cbor, opts, alloc)
	}
	if berr == nil {
		defer tape.destroy(&doc)
		mrec_doc: Fuzz_Model_Record
		defer destroy_fuzz_model_record(&mrec_doc, alloc)
		derr := model.load_document(&g_model, &doc, &mrec_doc, nil, lopts, alloc)
		if derr == nil {
			if !model_records_equal(&mrec_stream, &mrec_doc) {
				fc.fuzz_abort("model(fmt=%d): streaming load != load_document value mismatch", m_fmt)
			}
		} else {
			model.error_destroy(derr, alloc)
		}

		// Exercise `model.patch_document` (partial update merge onto existing struct).
		if (flags & 0x40) != 0 {
			if perr := model.patch_document(&g_model, &mrec_stream, &doc, nil, lopts, alloc); perr != nil {
				model.error_destroy(perr, alloc)
			}
		}
	}

	// 3. Direct buffer `dump` + `dump_document` + redaction + full reload value equality!
	// `exclude_unset = true` keeps optional format-validated fields (like `email`) omitted when unset.
	dopts := model.Dump_Opts{
		exclude_none     = (flags & 0x04) != 0,
		exclude_unset    = true,
		exclude_defaults = false,
		check            = (flags & 0x08) != 0,
		redact           = (flags & 0x80) != 0,
	}
	dumped, derr := json.dump(&g_model, &mrec_stream, dopts, write.Options{}, nil, alloc)
	if derr != nil {
		model.error_destroy(derr, alloc)
		return
	}
	defer delete(dumped, alloc)
	if rv := json.validate(dumped, .Json, reopts, alloc); fc.is_syntax_err(rv) {
		fc.fuzz_abort("model: json.dump emitted invalid JSON: %v", rv)
	}
	if !dopts.redact {
		mrec2: Fuzz_Model_Record
		defer destroy_fuzz_model_record(&mrec2, alloc)
		lerr2 := json.load(&g_model, dumped, &mrec2, .Json, nil, {budget = reopts.budget, scratch = alloc}, alloc)
		if lerr2 != nil {
			me, is_me := lerr2.(model.Model_Error)
			model.error_destroy(lerr2, alloc)
			if is_me && me.kind != .No_Memory && me.kind != .Exceeded {
				fc.fuzz_abort("model: dumped JSON failed reload: %v", me.kind)
			}
		} else if !model_records_equal(&mrec_stream, &mrec2) {
			fc.fuzz_abort("model: dump -> load value mismatch")
		}
	}

	// Also exercise direct YAML & CBOR dump when `m_fmt != 0`.
	if m_fmt == 1 {
		if ybytes, yerr := yaml.dump(&g_model, &mrec_stream, {}, write.Options{}, nil, alloc); yerr == nil {
			delete(ybytes, alloc)
		} else {
			model.error_destroy(yerr, alloc)
		}
	} else if m_fmt == 2 {
		if cbytes, cerr := cbor.dump(&g_model, &mrec_stream, .Cbor, {}, write.Options{}, nil, alloc); cerr == nil {
			delete(cbytes, alloc)
		} else {
			model.error_destroy(cerr, alloc)
		}
	}
}

@(export)
stury_fuzz_typed_model :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "typed_model", run_typed_model)
}

@(private = "file")
run_typed_model :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 2 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	src := fc.cursor_rest(cur)
	if len(src) > 16384 {
		return
	}
	opts := tape.Options{budget = fc.fuzz_budget(flags), scratch = alloc}
	reopts := tape.Options{budget = fc.REVALIDATE_BUDGET, scratch = alloc}
	uopts := typed.Unmarshal_Options{refuse_unknown = (flags & 0x80) != 0}

	slot := flags % 12
	switch {
	case slot < 8:
		check_typed_roundtrip(src, slot, uopts, opts, reopts, alloc)
	case slot == 8:
		// Flat tabular CSV marshal/unmarshal (`dsv/marshal*`).
		rows: []Fuzz_Flat_Row
		defer {
			for r in rows { delete(r.name, alloc) }
			delete(rows, alloc)
		}
		if dsv.unmarshal(src, &rows, .Csv, uopts, opts, alloc) == nil {
			if out, merr := dsv.marshal(&rows, .Csv, write.Options{}, nil, alloc); merr == nil {
				delete(out, alloc)
			}
		}
	case slot == 9:
		// INI / Dotenv typed reflection.
		row: Fuzz_Flat_Row
		defer delete(row.name, alloc)
		if (flags & 0x10) == 0 {
			if ini.unmarshal(src, &row, .Ini, uopts, opts, alloc) == nil {
				if out, merr := ini.marshal(&row, .Ini, write.Options{}, nil, alloc); merr == nil {
					delete(out, alloc)
				}
			}
		} else {
			if dotenv.unmarshal(src, &row, .Dotenv, uopts, opts, alloc) == nil {
				if out, merr := dotenv.marshal(&row, .Dotenv, write.Options{}, nil, alloc); merr == nil {
					delete(out, alloc)
				}
			}
		}
	case:
		// Slots 10 & 11: full `lib/schema/model` suite!
		check_model_deep(src, flags, opts, reopts, alloc)
	}
}
