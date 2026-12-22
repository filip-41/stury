package fuzz_schema

import "base:runtime"
import "core:c"
import "core:strings"
import "core:unicode/utf8"
import fc "fuzz:harness/common"
import "stury:formats/cbor"
import "stury:formats/dsv"
import "stury:formats/json"
import "stury:formats/toml"
import "stury:formats/xml"
import "stury:formats/yaml"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/check"
import "stury:lib/schema/ddl"
import "stury:lib/schema/gen"
import "stury:lib/schema/rules"
import "stury:lib/schema/schema"
import "stury:lib/schema/xsd"

// Engine-free harness: JSON Schema 3-way parity across JSON/YAML/TOML/CBOR,
// schema meta-ops (infer, sample, compat prover, `schema.write_schema`, `gen.write_odin`),
// and SQL DDL (with foreign-key checks) / XSD / DTD schema compilation + 3-way parity.

@(private = "file")
json_schema_reader :: proc "contextless" () -> schema.Schema_Reader {
	return {format = json.as(.Json), reads = json.reads(.Json)}
}

// Unified 3-way parity oracle: streaming verdict == streaming sink == built-document check
// across JSON (0), CSV (1), XML (2), YAML (3), TOML (4), and CBOR (5).
@(private = "file")
check_schema_parity :: proc(
	compiled: ^schema.Compiled,
	inst_b: []u8,
	kind: u8,
	budget: tape.Budget,
	label: string,
	alloc: runtime.Allocator,
) {
	copts := compiled.opts
	copts.budget = budget

	run_check :: proc(inst: []u8, plan: ^check.Plan, k: u8, o: check.Options, sink: ^check.Sink, a: runtime.Allocator) -> check.Result {
		switch k {
		case 0: return json.check(inst, plan, .Json, o, sink, a)
		case 1: return dsv.check(inst, plan, .Csv, o, sink, a)
		case 2: return xml.check(inst, plan, .Xml, o, sink, a)
		case 3: return yaml.check(inst, plan, .Yaml_1_2, o, sink, a)
		case 4: return toml.check(inst, plan, .Toml_1_1, o, sink, a)
		case 5: return cbor.check(inst, plan, .Cbor, o, sink, a)
		}
		return json.check(inst, plan, .Json, o, sink, a)
	}

	r_verdict := run_check(inst_b, &compiled.plan, kind, copts, nil, alloc)
	defer check.result_destroy(&r_verdict)
	if r_verdict.err.kind == .Exceeded || r_verdict.err.kind == .No_Memory || r_verdict.err.kind == .Walk {
		return
	}

	sink: check.Sink
	check.sink_init(&sink, alloc)
	defer check.sink_destroy(&sink)
	r_sink := run_check(inst_b, &compiled.plan, kind, copts, &sink, alloc)
	defer check.result_destroy(&r_sink)
	if r_sink.err.kind == .Exceeded || r_sink.err.kind == .No_Memory || r_sink.err.kind == .Walk {
		return
	}
	if r_verdict.valid != r_sink.valid {
		fc.fuzz_abort("%s: streaming verdict=%v != streaming sink=%v", label, r_verdict.valid, r_sink.valid)
	}
	if r_sink.valid && len(sink.entries) != 0 {
		fc.fuzz_abort("%s: streaming sink valid=true with %d error entries", label, len(sink.entries))
	}
	if !r_sink.valid && len(sink.entries) == 0 && r_sink.err.kind == .None {
		fc.fuzz_abort("%s: streaming sink valid=false with 0 error entries", label)
	}

	bopts := tape.Options{budget = budget, scratch = alloc}
	doc: tape.Document
	berr: tape.Error
	switch kind {
	case 0: doc, berr = json.build(inst_b, .Json, bopts, alloc)
	case 1: doc, berr = dsv.build(inst_b, .Csv, bopts, alloc)
	case 2: doc, berr = xml.build(inst_b, .Xml, bopts, alloc)
	case 3: doc, berr = yaml.build(inst_b, .Yaml_1_2, bopts, alloc)
	case 4: doc, berr = toml.build(inst_b, .Toml_1_1, bopts, alloc)
	case 5: doc, berr = cbor.build(inst_b, .Cbor, bopts, alloc)
	}
	if berr != nil {
		return
	}
	defer tape.destroy(&doc)

	r_doc := schema.check_document(compiled, &doc, nil, alloc)
	defer check.result_destroy(&r_doc)
	if r_doc.err.kind == .Exceeded || r_doc.err.kind == .No_Memory {
		return
	}
	if r_doc.valid != r_verdict.valid {
		fc.fuzz_abort("%s: streaming verdict=%v != check_document=%v", label, r_verdict.valid, r_doc.valid)
	}

	// 4th parity leg: `check.check_value` on JSON/YAML/TOML/CBOR (skipping XML/CSV lexical coercions).
	if kind == 0 || kind == 3 || kind == 4 || kind == 5 {
		if len(doc.nodes) > 0 && len(doc.nodes) <= 256 {
			rem := 256
			if val, ok := doc_to_rules_value(&doc, tape.ROOT, 0, &rem, alloc); ok {
				defer destroy_rules_value(val, alloc)
				r_val := check.check_value(val, &compiled.plan, copts, nil, alloc)
				defer check.result_destroy(&r_val)
				if r_val.err.kind == .None && r_val.valid != r_verdict.valid {
					fc.fuzz_abort("%s: streaming verdict=%v != check_value=%v", label, r_verdict.valid, r_val.valid)
				}
			}
		}
	}
}

@(private = "file")
doc_to_rules_value :: proc(doc: ^tape.Document, at: tape.Node_Index, depth: int, rem: ^int, alloc: runtime.Allocator) -> (rules.Value, bool) {
	if depth > 32 || rem^ <= 0 || at == tape.NO_NODE || uint(at) >= uint(len(doc.nodes)) {
		return nil, false
	}
	rem^ -= 1
	tok := doc.nodes[at]
	#partial switch tok.kind {
	case .Null:
		return rules.Null{}, true
	case .False:
		return false, true
	case .True:
		return true, true
	case .Number:
		num, ok := tape.node_number(doc, at)
		if !ok {
			return nil, false
		}
		switch num.kind {
		case .Int:   return i64(num.bits), true
		case .Uint:  return num.bits, true
		case .Float: return transmute(f64)num.bits, true
		case .Wide:
			s, buf, st := tape.decode_text(doc, tok, nil, alloc)
			if st != .Ok {
				return nil, false
			}
			if buf != nil {
				defer delete(buf, alloc)
			}
			cloned, cerr := strings.clone(s, alloc)
			if cerr != nil {
				return nil, false
			}
			return rules.Number_Text{text = cloned}, true
		}
	case .String, .Plain:
		s, buf, st := tape.decode_text(doc, tok, nil, alloc)
		if st != .Ok {
			return nil, false
		}
		if buf != nil {
			defer delete(buf, alloc)
		}
		cloned, cerr := strings.clone(s, alloc)
		if cerr != nil {
			return nil, false
		}
		return cloned, true
	case .Bytes:
		s, buf, st := tape.decode_text(doc, tok, nil, alloc)
		if st != .Ok {
			return nil, false
		}
		if buf != nil {
			defer delete(buf, alloc)
		}
		raw, rerr := make([]u8, len(s), alloc)
		if rerr != nil {
			return nil, false
		}
		copy(raw, s)
		return rules.Bytes(raw), true
	case .Array:
		r := tape.Reader{doc = doc}
		ch, cpres, cerr := tape.children(r, at, alloc)
		if cerr != nil || cpres != .Found {
			return nil, false
		}
		defer tape.destroy_children(&ch)
		elems := make([dynamic]rules.Value, 0, 8, alloc)
		for {
			_, vn, np := tape.next_child(r, &ch)
			if np != .Found {
				break
			}
			v, vok := doc_to_rules_value(doc, vn, depth + 1, rem, alloc)
			if !vok {
				for e in elems { destroy_rules_value(e, alloc) }
				delete(elems)
				return nil, false
			}
			append(&elems, v)
		}
		return elems[:], true
	case .Object:
		r := tape.Reader{doc = doc}
		ch, cpres, cerr := tape.children(r, at, alloc)
		if cerr != nil || cpres != .Found {
			return nil, false
		}
		defer tape.destroy_children(&ch)
		members := make([dynamic]rules.Member_Value, 0, 8, alloc)
		for {
			kn, vn, np := tape.next_child(r, &ch)
			if np != .Found {
				break
			}
			ktok := tape.cell_key(r, ch) if kn == tape.NO_NODE else doc.nodes[kn]
			ks, kbuf, kst := tape.decode_text(doc, ktok, nil, alloc)
			if kst != .Ok {
				for m in members { delete(m.key, alloc); destroy_rules_value(m.value, alloc) }
				delete(members)
				return nil, false
			}
			key_copy, kerr := strings.clone(ks, alloc)
			if kbuf != nil {
				delete(kbuf, alloc)
			}
			if kerr != nil {
				for m in members { delete(m.key, alloc); destroy_rules_value(m.value, alloc) }
				delete(members)
				return nil, false
			}
			v, vok := doc_to_rules_value(doc, vn, depth + 1, rem, alloc)
			if !vok {
				delete(key_copy, alloc)
				for m in members { delete(m.key, alloc); destroy_rules_value(m.value, alloc) }
				delete(members)
				return nil, false
			}
			append(&members, rules.Member_Value{key = key_copy, value = v})
		}
		return members[:], true
	}
	return nil, false
}

@(private = "file")
destroy_rules_value :: proc(v: rules.Value, alloc: runtime.Allocator) {
	switch x in v {
	case rules.Null, bool, i64, u64, f64, rules.Node_Ref:
	case rules.Number_Text:
		delete(x.text, alloc)
	case string:
		delete(x, alloc)
	case rules.Bytes:
		delete(([]u8)(x), alloc)
	case []rules.Value:
		for e in x { destroy_rules_value(e, alloc) }
		delete(x, alloc)
	case []rules.Member_Value:
		for m in x { delete(m.key, alloc); destroy_rules_value(m.value, alloc) }
		delete(x, alloc)
	}
}

// Exercises `schema.write_schema` (Draft 2020-12 serializer -> recompile) and `gen.write_odin` codegen.
@(private = "file")
exercise_schema_write_and_gen :: proc(
	desc: ^rules.Description,
	sample_doc: ^tape.Document,
	format_assert: bool,
	budget: tape.Budget,
	alloc: runtime.Allocator,
) {
	if sdoc, werr := schema.write_schema(desc, alloc); werr.kind == .None {
		defer tape.destroy(&sdoc)
		if jbytes, _, jerr := json.write(&sdoc, .Json, write.Options{}, alloc); jerr == nil {
			defer delete(jbytes, alloc)
			if recompiled, cerr := schema.compile_text(jbytes, {budget = budget, format_assert = format_assert, reader = json_schema_reader()}, alloc); cerr.kind == .None && recompiled != nil {
				defer schema.destroy(recompiled)
				if sample_doc != nil {
					res := schema.check_document(recompiled, sample_doc, nil, alloc)
					defer check.result_destroy(&res)
					if res.err.kind == .None && !res.valid {
						fc.fuzz_abort("schema.write_schema: recompiled written schema REJECTED valid source doc!")
					}
				}
			} else {
				schema.error_destroy(&cerr)
			}
		}
	} else {
		schema.error_destroy(&werr)
	}

	if code, gerr := gen.write_odin(desc, "fuzz_gen", format_assert, alloc); gerr == nil {
		defer delete(code, alloc)
		if !utf8.valid_string(code) {
			fc.fuzz_abort("gen.write_odin emitted invalid UTF-8")
		}
	} else {
		gen.error_destroy(gerr, alloc)
	}
}

// ---- JSON Schema 3-Way Parity across JSON / YAML / TOML / CBOR ----

@(export)
stury_fuzz_schema_json :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "schema_json", run_schema_json)
}

@(private = "file")
run_schema_json :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 3 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	inst_kinds := [4]u8{0, 0, 3, 4} // 50% JSON, 25% YAML, 25% TOML (CBOR on bit 0x20)
	kind := u8(5) if (flags & 0x30) == 0x30 else inst_kinds[(flags >> 4) & 0x03]
	schema_b, inst_b: []u8
	if kind == 5 {
		schema_b, inst_b = fc.cursor_split_len(cur)
	} else {
		schema_b, inst_b = fc.cursor_split_nul(cur)
	}
	if len(schema_b) > 16384 || len(inst_b) > 16384 {
		return
	}

	drafts := [5]schema.Draft{.D2020_12, .D2019_09, .D07, .D06, .D04}
	budget := fc.fuzz_budget(flags, query_mode = true)
	sopts := schema.Options{
		draft         = drafts[flags % 5],
		format_assert = (flags & 0x08) != 0,
		budget        = budget,
		reader        = json_schema_reader(),
	}

	compiled, cerr := schema.compile_text(schema_b, sopts, alloc)
	if cerr.kind != .None || compiled == nil {
		schema.error_destroy(&cerr)
		return
	}
	defer schema.destroy(compiled)

	check_schema_parity(compiled, inst_b, kind, budget, "schema_json", alloc)
}

// ---- Schema Meta-Operations: infer, sample, compat prover, write_schema, gen.write_odin ----

@(export)
stury_fuzz_schema_ops :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "schema_ops", run_schema_ops)
}

@(private = "file")
run_schema_ops :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 3 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	mode := flags & 0x03
	budget := fc.fuzz_budget(flags, query_mode = true)

	switch mode {
	case 0:
		// Infer soundness + `schema.write_schema` + `gen.write_odin`.
		src := fc.cursor_rest(cur)
		if len(src) > 16384 {
			return
		}
		doc, berr := json.build(src, .Json, tape.Options{budget = budget, scratch = alloc}, alloc)
		if berr != nil {
			return
		}
		defer tape.destroy(&doc)

		inf: schema.Inferred
		defer schema.inferred_destroy(&inf)
		if ierr := schema.infer_document(&inf, &doc, tape.ROOT, alloc); ierr != nil {
			return
		}
		desc, derr := schema.inferred(&inf, alloc)
		if derr != nil {
			return
		}
		defer rules.description_destroy(&desc)

		compiled, cerr := schema.compile_description(&desc, {budget = budget}, alloc)
		if cerr.kind != .None || compiled == nil {
			kind := cerr.kind
			ckind := cerr.compile_err.kind
			is_oom := kind == .No_Memory || kind == .Parse || (kind == .Compile && ckind == .No_Memory)
			schema.error_destroy(&cerr)
			if !is_oom {
				fc.fuzz_abort("schema.infer: compile_description failed on inferred schema: %v (compile=%v)", kind, ckind)
			}
			return
		}
		defer schema.destroy(compiled)

		res := schema.check_document(compiled, &doc, nil, alloc)
		defer check.result_destroy(&res)
		if res.err.kind == .None && !res.valid {
			fc.fuzz_abort("schema.infer: inferred schema REJECTED its own source document!")
		}

		exercise_schema_write_and_gen(&desc, &doc, (flags & 0x08) != 0, budget, alloc)

	case 1:
		// Sample soundness + `schema.write_schema` + `gen.write_odin`.
		src := fc.cursor_rest(cur)
		if len(src) > 16384 {
			return
		}
		compiled, cerr := schema.compile_text(src, {budget = budget, format_assert = (flags & 0x08) != 0, reader = json_schema_reader()}, alloc)
		if cerr.kind != .None || compiled == nil {
			schema.error_destroy(&cerr)
			return
		}
		defer schema.destroy(compiled)

		if (flags & 0x10) != 0 {
			exercise_schema_write_and_gen(compiled.description, nil, (flags & 0x08) != 0, budget, alloc)
		}

		sopts := schema.Sample_Options{
			seed  = u64(flags) + 1,
			count = 2,
			depth = 4,
			tries = 8,
			size  = 4,
		}
		docs, serr := schema.sample(compiled.description, sopts, alloc)
		if serr.kind != .None {
			schema.error_destroy(&serr)
			return
		}
		defer {
			for &d in docs { tape.destroy(&d) }
			delete(docs, alloc)
		}
		for &d in docs {
			res := schema.check_document(compiled, &d, nil, alloc)
			defer check.result_destroy(&res)
			if res.err.kind == .None && !res.valid {
				fc.fuzz_abort("schema.sample: generated sample FAILED its own schema!")
			}
		}

	case 2, 3:
		// Compat prover soundness.
		s1_b, s2_b, inst_b := fc.cursor_split_3(cur)
		if len(s1_b) > 8192 || len(s2_b) > 8192 || len(inst_b) > 8192 {
			return
		}
		sopts := schema.Options{budget = budget, reader = json_schema_reader()}
		c_old, e1 := schema.compile_text(s1_b, sopts, alloc)
		if e1.kind != .None || c_old == nil {
			schema.error_destroy(&e1)
			return
		}
		defer schema.destroy(c_old)

		c_new, e2 := schema.compile_text(s2_b, sopts, alloc)
		if e2.kind != .None || c_new == nil {
			schema.error_destroy(&e2)
			return
		}
		defer schema.destroy(c_new)

		cmp, cmperr := schema.compare(c_old.description, c_new.description, {}, alloc)
		if cmperr != nil {
			return
		}
		defer schema.comparison_destroy(&cmp)

		if cmp.old_in_new.verdict == .No && len(cmp.old_in_new.witness.nodes) > 0 {
			ro := schema.check_document(c_old, &cmp.old_in_new.witness, nil, alloc)
			defer check.result_destroy(&ro)
			rn := schema.check_document(c_new, &cmp.old_in_new.witness, nil, alloc)
			defer check.result_destroy(&rn)
			if ro.err.kind == .None && rn.err.kind == .None && (!ro.valid || rn.valid) {
				fc.fuzz_abort("schema.compare: invalid old_in_new witness (old=%v, new=%v)", ro.valid, rn.valid)
			}
		}
		if cmp.new_in_old.verdict == .No && len(cmp.new_in_old.witness.nodes) > 0 {
			rn := schema.check_document(c_new, &cmp.new_in_old.witness, nil, alloc)
			defer check.result_destroy(&rn)
			ro := schema.check_document(c_old, &cmp.new_in_old.witness, nil, alloc)
			defer check.result_destroy(&ro)
			if rn.err.kind == .None && ro.err.kind == .None && (!rn.valid || ro.valid) {
				fc.fuzz_abort("schema.compare: invalid new_in_old witness (new=%v, old=%v)", rn.valid, ro.valid)
			}
		}

		if inst_doc, iberr := json.build(inst_b, .Json, tape.Options{budget = budget, scratch = alloc}, alloc); iberr == nil {
			defer tape.destroy(&inst_doc)
			ro := schema.check_document(c_old, &inst_doc, nil, alloc)
			defer check.result_destroy(&ro)
			rn := schema.check_document(c_new, &inst_doc, nil, alloc)
			defer check.result_destroy(&rn)
			if ro.err.kind == .None && rn.err.kind == .None {
				if cmp.old_in_new.verdict == .Yes && ro.valid && !rn.valid {
					fc.fuzz_abort("schema.compare: prover claimed old_in_new=Yes, but instance passed old and FAILED new!")
				}
				if cmp.new_in_old.verdict == .Yes && rn.valid && !ro.valid {
					fc.fuzz_abort("schema.compare: prover claimed new_in_old=Yes, but instance passed new and FAILED old!")
				}
			}
		}
	}
}

// ---- SQL DDL (including Foreign Keys), XSD & DTD Schema Compilers + 3-Way Parity ----

@(export)
stury_fuzz_schema_ddl_xsd :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "schema_ddl_xsd", run_schema_ddl_xsd)
}

@(private = "file")
exercise_ddl_fk :: proc(desc: ^rules.Description, inst_b: []u8, budget: tape.Budget, alloc: runtime.Allocator) {
	sext, is_sql := desc.ext.(rules.Sql_Table_Ext)
	if !is_sql || len(sext.foreign_keys) == 0 {
		return
	}
	doc, berr := json.build(inst_b, .Json, {budget = budget, scratch = alloc}, alloc)
	if berr != nil {
		return
	}
	defer tape.destroy(&doc)
	r := tape.Reader{doc = &doc}
	root_idx, rp := tape.root(r)
	if rp != .Found || int(root_idx) >= len(doc.nodes) || doc.nodes[root_idx].kind != .Array {
		return
	}
	col_names := make([dynamic]string, 0, 8, alloc)
	col_idx := make(map[string]int, 8, alloc)
	defer {
		delete(col_names)
		delete(col_idx)
	}
	for fk in sext.foreign_keys {
		for c in fk.columns {
			if _, ok := col_idx[c]; !ok {
				col_idx[c] = len(col_names)
				if _, aerr := append(&col_names, c); aerr != nil { return }
			}
		}
		ref_cols := fk.ref_columns if len(fk.ref_columns) > 0 else sext.primary_key
		for c in ref_cols {
			if _, ok := col_idx[c]; !ok {
				col_idx[c] = len(col_names)
				if _, aerr := append(&col_names, c); aerr != nil { return }
			}
		}
	}
	ncols := len(col_names)
	if ncols == 0 {
		return
	}
	cells := make([dynamic]Maybe(string), 0, ncols * 4, alloc)
	owned_vals := make([dynamic]string, 0, 8, alloc)
	defer {
		for s in owned_vals { delete(s, alloc) }
		delete(owned_vals)
		delete(cells)
	}
	n_rows, lp, lerr := tape.length(r, root_idx, alloc)
	if lerr != nil || lp != .Found {
		return
	}
	for ri in 0 ..< min(n_rows, 16) {
		elem, ep := tape.element(r, root_idx, ri)
		if ep != .Found || int(elem) >= len(doc.nodes) || doc.nodes[elem].kind != .Object {
			continue
		}
		row_base := len(cells)
		if resize(&cells, row_base + ncols) != nil { return }
		if ch, cp, ce := tape.children(r, elem, alloc); ce == nil && cp == .Found {
			defer tape.destroy_children(&ch)
			for ci := 0; ci < 16; ci += 1 {
				kn, vn, np := tape.next_child(r, &ch)
				if np != .Found { break }
				ktok := tape.cell_key(r, ch) if kn == tape.NO_NODE else doc.nodes[kn]
				ks, kbuf, kst := tape.decode_text(&doc, ktok, nil, alloc)
				if kst != .Ok { continue }
				cidx, needed := col_idx[ks]
				if kbuf != nil { delete(kbuf, alloc) }
				if !needed { continue }

				vs := ""
				vbuf: []u8
				if doc.nodes[vn].kind == .String {
					if s, b, st := tape.decode_text(&doc, doc.nodes[vn], nil, alloc); st == .Ok {
						vs, vbuf = s, b
					}
				} else if doc.nodes[vn].kind == .Number {
					tok := doc.nodes[vn]
					vs = string(tape.span_bytes(&doc, tok.lo, tok.n))
				}
				v_owned, verr := strings.clone(vs, alloc)
				if vbuf != nil { delete(vbuf, alloc) }
				if verr != nil { continue }
				if _, aerr := append(&owned_vals, v_owned); aerr != nil {
					delete(v_owned, alloc)
					continue
				}
				cells[row_base + cidx] = v_owned
			}
		}
	}
	if vs, ferr := ddl.check_self_foreign_keys_flat(sext.foreign_keys, sext.schema_name, sext.table_name, sext.primary_key, col_names[:], cells[:], alloc); ferr == nil {
		ddl.fk_violations_destroy(vs, alloc)
	}
}

@(private = "file")
run_schema_ddl_xsd :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 3 {
		return
	}
	flags, _ := fc.cursor_u8(cur)
	schema_b, inst_b := fc.cursor_split_nul(cur)
	if len(schema_b) > 16384 || len(inst_b) > 16384 {
		return
	}
	budget := fc.fuzz_budget(flags, query_mode = true)

	desc: rules.Description
	has_desc := false
	defer if has_desc { rules.description_destroy(&desc) }

	inst_kind: u8
	label: string
	is_ddl := false

	switch flags % 3 {
	case 0:
		d, derr := ddl.compile_description(schema_b, ddl.Compile_Options{}, alloc)
		if derr.kind != .None {
			ddl.error_destroy(&derr)
			return
		}
		desc, has_desc, is_ddl = d, true, true
		inst_kind = 1 if (flags & 0x08) != 0 else 0
		label = "schema_ddl"
	case 1:
		xdoc, berr := xml.build(schema_b, .Xml, tape.Options{budget = budget, dups = .Group, scratch = alloc}, alloc)
		if berr != nil {
			return
		}
		defer tape.destroy(&xdoc)
		d, xerr := xsd.compile_xsd(&xdoc, {budget = budget}, alloc)
		if xerr.kind != .None {
			xsd.error_destroy(&xerr)
			return
		}
		desc, has_desc = d, true
		inst_kind = 2
		label = "schema_xsd"
	case 2:
		d, xerr := xsd.compile_dtd(schema_b, {budget = budget}, alloc)
		if xerr.kind != .None {
			xsd.error_destroy(&xerr)
			return
		}
		desc, has_desc = d, true
		inst_kind = 2
		label = "schema_dtd"
	}

	compiled, cerr := schema.compile_description(&desc, {budget = budget}, alloc)
	if cerr.kind != .None || compiled == nil {
		schema.error_destroy(&cerr)
		return
	}
	defer schema.destroy(compiled)

	check_schema_parity(compiled, inst_b, inst_kind, budget, label, alloc)
	if is_ddl {
		exercise_ddl_fk(&desc, inst_b, budget, alloc)
	}
}
