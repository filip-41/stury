// Shared freestanding tape/document assertion helpers for WebAssembly format probes.
package wasmutil

import "base:runtime"
import "stury:lib/core/tape"

// Builds a single-path `tape.Demand` for `steps`.
demand_for :: proc(steps: ..tape.Step) -> (tape.Demand, runtime.Allocator_Error) {
	paths := [1][]tape.Step{steps}
	return tape.demand_of(paths[:])
}

// Walks `steps` (`Name` and `Index`) from `tape.ROOT` in `doc`.
path_node :: proc(doc: ^tape.Document, steps: ..tape.Step) -> (tape.Node_Index, tape.Presence) {
	r := tape.Reader{doc = doc}
	cur := tape.ROOT
	for step in steps {
		pres: tape.Presence
		#partial switch s in step {
		case tape.Name:
			cur, pres = tape.member(r, cur, string(s))
		case tape.Index:
			cur, pres = tape.element(r, cur, int(s))
		case:
			return tape.NO_NODE, .Wrong_Kind
		}
		if pres != .Found {
			return cur, pres
		}
	}
	return cur, .Found
}

// Reports whether `idx` in `doc` decodes as integer `want`.
node_int_eq :: proc "contextless" (doc: ^tape.Document, idx: tape.Node_Index, want: u64) -> bool {
	num, ok := tape.node_number(doc, idx)
	return ok && num.kind == .Int && num.bits == want
}

// Reports whether `idx` in `doc` decodes to text `want` (up to 128 bytes).
node_text_eq :: proc "contextless" (doc: ^tape.Document, idx: tape.Node_Index, want: string) -> bool {
	buf: [128]u8
	s, ok := tape.node_text(doc, idx, buf[:])
	return ok && s == want
}

// Reports whether `steps` in `doc` resolves to integer `want`.
path_int_eq :: proc(doc: ^tape.Document, want: u64, steps: ..tape.Step) -> bool {
	idx, pres := path_node(doc, ..steps)
	return pres == .Found && node_int_eq(doc, idx, want)
}

// Reports whether `steps` in `doc` resolves to text `want`.
path_text_eq :: proc(doc: ^tape.Document, want: string, steps: ..tape.Step) -> bool {
	idx, pres := path_node(doc, ..steps)
	return pres == .Found && node_text_eq(doc, idx, want)
}

// Reports whether scan answer `(path_idx, hit)` in `doc` is `.Found` and equals integer `want`.
answer_int_eq :: proc "contextless" (doc: ^tape.Document, path_idx, hit: int, want: u64) -> bool {
	ni, pres, _ := tape.answer(tape.Reader{doc = doc}, path_idx, hit)
	return pres == .Found && node_int_eq(doc, ni, want)
}

// Reports whether scan answer `(path_idx, hit)` in `doc` is `.Found` and decodes to text `want`.
answer_text_eq :: proc "contextless" (doc: ^tape.Document, path_idx, hit: int, want: string) -> bool {
	ni, pres, _ := tape.answer(tape.Reader{doc = doc}, path_idx, hit)
	return pres == .Found && node_text_eq(doc, ni, want)
}

// Reports whether a `find` span answer is `.Found` and its raw slice equals `want`.
span_eq :: proc "contextless" (src: []u8, ans: tape.Span_Answer, want: string) -> bool {
	return ans.outcome == .Found && bytes_eq_str(src[ans.lo:ans.hi], want)
}

// Reports whether a `find` span answer is `.Found` and decodes under `f` as integer `want`.
span_int_eq :: proc "contextless" (f: ^tape.Format, src: []u8, ans: tape.Span_Answer, want: u64) -> bool {
	if ans.outcome != .Found {
		return false
	}
	num, ok := tape.node_number(f, src, tape.answer_node(ans))
	return ok && num.kind == .Int && num.bits == want
}

// Reports whether a `find` span answer is `.Found` and decodes under `f` to text `want`.
span_text_eq :: proc "contextless" (f: ^tape.Format, src: []u8, ans: tape.Span_Answer, want: string) -> bool {
	if ans.outcome != .Found {
		return false
	}
	buf: [128]u8
	s, ok := tape.node_text(f, src, tape.answer_node(ans), buf[:])
	return ok && s == want
}

// Reports whether `node` in `doc` has namespace URI `want`.
node_ns_eq :: proc "contextless" (doc: ^tape.Document, node: tape.Node_Index, want: string) -> bool {
	ns, p := tape.namespace(doc, node)
	return p == .Found && ns == want
}

// Reports whether `steps` in `doc` resolves to a node with namespace URI `want`.
path_ns_eq :: proc(doc: ^tape.Document, want: string, steps: ..tape.Step) -> bool {
	idx, p := path_node(doc, ..steps)
	return p == .Found && node_ns_eq(doc, idx, want)
}

// Reports whether `node` in `doc` carries an `.Attribute` fact `(name, value)`.
has_attr :: proc "contextless" (doc: ^tape.Document, node: tape.Node_Index, name, value: string) -> bool {
	kbuf, vbuf: [64]u8
	for f in tape.facts_of(doc, node) {
		if f.kind != .Attribute {
			continue
		}
		kt, vt := tape.attribute(doc, f)
		kn, kok := tape.node_text(doc, kt, kbuf[:])
		if !kok || kn != name {
			continue
		}
		kv, vok := tape.node_text(doc, vt, vbuf[:])
		if vok && kv == value {
			return true
		}
	}
	return false
}

// Reports whether `steps` in `doc` resolves to a node carrying an `.Attribute` fact `(name, value)`.
path_has_attr :: proc(doc: ^tape.Document, name, value: string, steps: ..tape.Step) -> bool {
	idx, p := path_node(doc, ..steps)
	return p == .Found && has_attr(doc, idx, name, value)
}
