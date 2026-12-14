package fuzz_fmtcheck

import "base:runtime"
import "core:bytes"
import "core:math"
import "core:strings"
import fc "fuzz:harness/common"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/ops/diff"
import "stury:lib/ops/write"

Format_Check_Flags :: struct {
	allow_html_recovery:   bool,
	allow_yaml_stream_gap: bool,
	check_roundtrip_diff:  bool,
	check_idempotence:     bool,
	reval_strip_tolerate:  bool,
	forbid_write_refusal:  bool,
	is_json_family:        bool,
	skip_secondary:        bool,
}

Harvested_Path :: struct {
	steps: [3]tape.Step,
	len:   int,
}

// Harvests real paths (up to depth 3) from a built document for edit/scan/find fuzzers.
harvest_paths :: proc(
	doc: ^tape.Document,
	out: ^[dynamic]Harvested_Path,
	keys_buf: ^[dynamic]string,
	alloc: runtime.Allocator,
	include_root := true,
	max_keys := 12,
) {
	r := tape.Reader{doc = doc}
	root_idx, rpres := tape.root(r)
	if rpres != .Found || root_idx == tape.NO_NODE || int(root_idx) >= len(doc.nodes) {
		return
	}
	if include_root {
		_, _ = append(out, Harvested_Path{len = 0})
	}

	root_kind := doc.nodes[root_idx].kind
	if root_kind == .Object {
		ch, cpres, cerr := tape.children(r, root_idx, alloc)
		if cerr != nil || cpres != .Found {
			return
		}
		defer tape.destroy_children(&ch)
		seen := 0
		for seen < max_keys {
			kn, vn, np := tape.next_child(r, &ch)
			if np != .Found {
				break
			}
			ktok := tape.cell_key(r, ch) if kn == tape.NO_NODE else doc.nodes[kn]
			kstr, kbuf, st := tape.decode_text(doc, ktok, nil, alloc)
			if st != .Ok {
				continue
			}
			kcopy, kerr := strings.clone(kstr, alloc)
			if kbuf != nil {
				delete(kbuf, alloc)
			}
			if kerr != nil {
				continue
			}
			_, _ = append(keys_buf, kcopy)
			hp := Harvested_Path{len = 1}
			hp.steps[0] = tape.Name(kcopy)
			_, _ = append(out, hp)
			seen += 1

			if int(vn) < len(doc.nodes) {
				vkind := doc.nodes[vn].kind
				if vkind == .Array {
					hp2 := Harvested_Path{len = 2}
					hp2.steps[0] = tape.Name(kcopy)
					hp2.steps[1] = tape.Index(0)
					_, _ = append(out, hp2)
				} else if vkind == .Object {
					ch2, cp2, ce2 := tape.children(r, vn, alloc)
					if ce2 == nil && cp2 == .Found {
						defer tape.destroy_children(&ch2)
						if kn2, vn2, np2 := tape.next_child(r, &ch2); np2 == .Found {
							ktok2 := tape.cell_key(r, ch2) if kn2 == tape.NO_NODE else doc.nodes[kn2]
							if ks2, kb2, st2 := tape.decode_text(doc, ktok2, nil, alloc); st2 == .Ok {
								kc2, ke2 := strings.clone(ks2, alloc)
								if kb2 != nil {
									delete(kb2, alloc)
								}
								if ke2 == nil {
									_, _ = append(keys_buf, kc2)
									hp2 := Harvested_Path{len = 2}
									hp2.steps[0] = tape.Name(kcopy)
									hp2.steps[1] = tape.Name(kc2)
									_, _ = append(out, hp2)
									if int(vn2) < len(doc.nodes) && doc.nodes[vn2].kind == .Array {
										hp3 := Harvested_Path{len = 3}
										hp3.steps[0] = tape.Name(kcopy)
										hp3.steps[1] = tape.Name(kc2)
										hp3.steps[2] = tape.Index(0)
										_, _ = append(out, hp3)
									}
								}
							}
						}
					}
				}
			}
		}
	} else if root_kind == .Array {
		n, pres, lerr := tape.length(r, root_idx, alloc)
		if lerr == nil && pres == .Found {
			for i := 0; i < min(n, 6); i += 1 {
				hp := Harvested_Path{len = 1}
				hp.steps[0] = tape.Index(i)
				_, _ = append(out, hp)
			}
		}
	}
}

@(private = "file")
is_nan_node :: proc(doc: ^tape.Document, idx: tape.Node_Index) -> bool {
	if idx == tape.NO_NODE || int(idx) >= len(doc.nodes) {
		return false
	}
	if doc.nodes[idx].kind != .Number {
		return false
	}
	num, ok := tape.node_number(doc, idx)
	if !ok || num.kind != .Float {
		return false
	}
	return math.is_nan(transmute(f64)num.bits)
}

check_roundtrip_diff :: proc(doc1, doc2: ^tape.Document, label: string, alloc: runtime.Allocator) {
	dres, derr := diff.diff_documents(doc1, doc2, {}, alloc)
	if derr != nil {
		return
	}
	defer diff.destroy_result(&dres)
	if dres.too_deep || dres.partial {
		return
	}
	for ch in dres.changes {
		if ch.op == .Changed && is_nan_node(doc1, ch.old_node) && is_nan_node(doc2, ch.new_node) {
			continue
		}
		fc.fuzz_abort("%s: round-trip semantic diff (op=%v, total=%d, truncated=%v)", label, ch.op, len(dres.changes), dres.truncated)
	}
}

@(private = "file")
check_idempotence_bytes :: proc(out1, out2: []u8, label: string) {
	if !bytes.equal(out1, out2) {
		fc.fuzz_abort("%s: write is not idempotent (len %d vs %d)", label, len(out1), len(out2))
	}
}

check_json_valid :: proc(raw: []u8, label: string, alloc: runtime.Allocator) {
	if len(raw) == 0 {
		return
	}
	jopts := tape.Options{budget = fc.REVALIDATE_BUDGET, scratch = alloc}
	if jv := json.validate(raw, .Json, jopts, alloc); fc.is_syntax_err(jv) {
		fc.fuzz_abort("%s: emitted invalid JSON: %v", label, jv)
	}
}

// Writes `doc` to another format, validates emitted syntax, and asserts fact conservation:
// every fact present in `doc` that the target format cannot represent must appear in `dropped`.
check_cross_facts :: proc(
	doc: ^tape.Document,
	spec: $S,
	$write_fn: proc(doc: ^tape.Document, spec: S, opts: write.Options, alloc: runtime.Allocator) -> ([]u8, tape.Facts, write.Error),
	$validate_fn: proc(src: []u8, spec: S, opts: tape.Options, alloc: runtime.Allocator) -> tape.Error,
	target_caps: tape.Facts,
	label: string,
	alloc: runtime.Allocator,
) {
	out, dropped, werr := write_fn(doc, spec, write.Options{}, alloc)
	if werr != nil {
		return
	}
	defer delete(out, alloc)
	reopts := tape.Options{budget = fc.REVALIDATE_BUDGET, scratch = alloc}
	if rv := validate_fn(out, spec, reopts, alloc); fc.is_syntax_err(rv) {
		fc.fuzz_abort("%s: emitted invalid output: %v", label, rv)
	}
	if unacct := (doc.present - target_caps) - dropped; unacct != {} {
		fc.fuzz_abort("%s: unaccounted dropped facts %v (present=%v dropped=%v)", label, unacct, doc.present, dropped)
	}
}

@(private = "file")
check_json_facts :: proc(doc: ^tape.Document, label: string, alloc: runtime.Allocator) {
	check_cross_facts(doc, json.Spec.Json, json.write, json.validate, {}, label, alloc)
}

// Parametric engine-free format invariant checker (zero closure boilerplate):
// - rejects Bad_Option regressions
// - validate == build syntax parity
// - write refusal checks, strict re-validation, semantic round-trip diff, canonical idempotence
// - cross-format JSON conversion validity + dropped-facts conservation (`doc.present - dropped == {}`)
// Optionally returns a valid built document when caller passes `out_doc != nil` (caller must destroy).
fuzz_format :: proc(
	src: []u8,
	spec: $S,
	$validate_fn: proc(src: []u8, spec: S, opts: tape.Options, alloc: runtime.Allocator) -> tape.Error,
	$build_fn: proc(src: []u8, spec: S, opts: tape.Options, alloc: runtime.Allocator) -> (tape.Document, tape.Error),
	$write_fn: proc(doc: ^tape.Document, spec: S, opts: write.Options, alloc: runtime.Allocator) -> ([]u8, tape.Facts, write.Error),
	opts: tape.Options,
	wopts: write.Options,
	cf: Format_Check_Flags,
	label: string,
	alloc: runtime.Allocator,
	out_doc: ^tape.Document = nil,
) -> bool {
	if len(src) > 65536 {
		return false
	}

	verr := validate_fn(src, spec, opts, alloc)
	// Non-tabular `validate` intentionally refuses `dups == .Refuse` (allocation-free validate cannot track dup keys).
	if fc.is_bad_option(verr) && opts.dups != .Refuse {
		fc.fuzz_abort("%s: validate returned Bad_Option: %v", label, verr)
	}

	doc, berr := build_fn(src, spec, opts, alloc)
	if fc.is_bad_option(berr) {
		fc.fuzz_abort("%s: build returned Bad_Option: %v", label, berr)
	}
	keep_doc := false
	defer if berr == nil && !keep_doc {
		tape.destroy(&doc)
	}

	if (!cf.allow_yaml_stream_gap && verr == nil && fc.is_syntax_err(berr)) ||
		(!cf.allow_html_recovery && fc.is_syntax_err(verr) && berr == nil) {
		fc.fuzz_abort("%s: validate=%v vs build=%v parity mismatch", label, verr, berr)
	}
	if berr != nil {
		return false
	}

	out, _, werr := write_fn(&doc, spec, wopts, alloc)
	if werr != nil {
		#partial switch e in werr {
		case runtime.Allocator_Error:
		case tape.Bad_Option:
			fc.fuzz_abort("%s: write returned Bad_Option: %v", label, e)
		case write.Refused:
			if cf.forbid_write_refusal {
				fc.fuzz_abort("%s: unexpected write.Refused: %v", label, e)
			}
		case:
			fc.fuzz_abort("%s: unexpected write error: %v", label, werr)
		}
	} else {
		defer delete(out, alloc)

		reopts := opts
		reopts.budget = fc.REVALIDATE_BUDGET
		if cf.reval_strip_tolerate {
			reopts.tolerate = {}
		}

		if !cf.allow_html_recovery || verr == nil {
			reval_vopts := reopts
			if reval_vopts.dups == .Refuse {
				reval_vopts.dups = .Default
			}
			if rv := validate_fn(out, spec, reval_vopts, alloc); fc.is_syntax_err(rv) {
				fc.fuzz_abort("%s: written output failed re-validation: %v", label, rv)
			}
		}

		doc2, berr2 := build_fn(out, spec, reopts, alloc)
		if berr2 != nil {
			if fc.is_syntax_err(berr2) {
				fc.fuzz_abort("%s: written output failed rebuild: %v", label, berr2)
			}
		} else {
			defer tape.destroy(&doc2)
			if cf.check_roundtrip_diff && opts.dups != .All && opts.dups != .Group {
				check_roundtrip_diff(&doc, &doc2, label, alloc)
			}
			if cf.check_idempotence && !cf.skip_secondary {
				if out2, _, werr2 := write_fn(&doc2, spec, wopts, alloc); werr2 == nil {
					defer delete(out2, alloc)
					check_idempotence_bytes(out, out2, label)
				}
			}
		}
	}

	// Cross-format conversion to strict RFC 8259 JSON + dropped-facts conservation.
	if !cf.is_json_family && !cf.skip_secondary {
		check_json_facts(&doc, label, alloc)
	}

	if out_doc != nil {
		out_doc^ = doc
		keep_doc = true
	}
	return true
}
