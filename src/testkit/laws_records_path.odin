// Record-stream path law: records at a container path across duplicate-key policies.
package testkit

import "base:runtime"
import "core:slice"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"

// The law of records at a path over `src`, under each policy for repeated keys: for each value a path of names and
// places from the start reaches in the build that keeps every member, the records under `.Elements` or `.Members`
// are the children of the containers of the framing's kind the path takes, as written, each from its first byte, a
// tag's where it has one, to its end with its key, and each record's scan document is the build's subtree of the
// child. A `Name` step takes the first member of its key under `.First`, every one in document order under `.Group`,
// and under `.Last` each in turn, until one is met once a record was given, which ends the records with
// `.Duplicate_Key` at its key. A value the path reaches last of another kind ends the records with
// `tape.Bad_Option{"framing"}`, under `.Last` once no later member may take its place, and a path the text has no
// value for holds no records. The records end with the verdict `validate` gives for the text, or a refusal before it.
// Returns the containers whose records it read.
records_at_agree :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, name: string) -> (read: int) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	every := opts
	every.dups = .All
	doc, err := reads.build(f, src, every, context.allocator)
	defer tape.destroy(&doc)
	whole := tape.Demand{}
	derr: runtime.Allocator_Error
	if whole, derr = tape.demand_of({{}}); derr != nil {
		return
	}
	defer tape.destroy(&whole)
	Got :: struct {
		lo, hi: u64,
		key:    tape.Token,
		doc:    tape.Document,
	}
	records_of :: proc(reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, framing: tape.Framing, path: []tape.Step, demand: ^tape.Demand) -> (got: [dynamic]Got, end: tape.Error) {
		got = make([dynamic]Got, context.temp_allocator)
		r, e := reads.records(f, src, framing, opts, path, context.allocator)
		if e != nil {
			return got, e
		}
		defer tape.destroy_records(r)
		out: [2]tape.Record
		docs: [2]tape.Document
		for {
			n := tape.records_scan(r, demand, out[:], docs[:])
			for k in 0 ..< n {
				c, err := tape.clone_document(&docs[k])
				assert(err == nil, "a clone of a record's document was refused")
				append(&got, Got{out[k].lo, out[k].hi, out[k].key, c})
			}
			if n < len(out) {
				break
			}
		}
		return got, r.err
	}
	free_got :: proc(got: [dynamic]Got) {
		for &g in got {
			tape.destroy(&g.doc)
		}
	}
	refusal :: proc(e: tape.Error) -> bool {
		x, fault := e.(tape.Fault)
		return e == tape.Error(tape.Bad_Option{"framing"}) || fault && x.kind == .Duplicate_Key
	}
	for dups in ([]tape.Duplicates{.Default, .First, .Last, .Group, .All}) {
		o := opts
		o.dups = dups
		verdict := reads.validate(f, src, o, context.allocator)
		if !tape.path_dups(f, o) {
			for path in ([][]tape.Step{{tape.Name("a")}, {tape.Index(0)}}) {
				got, end := records_of(reads, f, src, o, .Elements, path, &whole)
				free_got(got)
				testing.expectf(t, len(got) == 0 && end == tape.Error(tape.Bad_Option{"dups"}), "%s %v: records at %v under %v: %d records, %v", name, f.name, path, dups, len(got), end)
			}
			continue
		}
		if err != nil {
			for path in ([][]tape.Step{{tape.Name("a")}, {tape.Index(0)}, {tape.Index(0), tape.Index(0)}}) {
				for framing in ([]tape.Framing{.Elements, .Members}) {
					got, end := records_of(reads, f, src, o, framing, path, &whole)
					free_got(got)
					testing.expectf(t, same_refusal(end, verdict) || refusal(end), "%s %v: records at %v %v under %v: %v, validate %v", name, f.name, path, framing, dups, end, verdict)
				}
			}
			continue
		}
		read += records_at_policy(t, reads, f, src, o, &doc, &whole, name, records_of, free_got)
	}
	return
}

// `records_at_agree` under the policy of `opts` over a valid `src`, whose build keeps every member in `doc`.
@(private = "file")
records_at_policy :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, doc: ^tape.Document, whole: ^tape.Demand, name: string, records_of: proc(reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, framing: tape.Framing, path: []tape.Step, demand: ^tape.Demand) -> (got: [dynamic]$G, end: tape.Error), free_got: proc(got: [dynamic]G)) -> (read: int) {
	dups := f.dups if opts.dups == .Default else opts.dups
	r := tape.Reader{doc, nil}
	reached := make([dynamic][]tape.Step, context.temp_allocator)
	Reach :: struct {
		path: []tape.Step,
		at:   tape.Node_Index,
	}
	todo := make([dynamic]Reach, context.temp_allocator)
	append(&todo, Reach{nil, tape.ROOT})
	for i := 0; i < len(todo) && len(todo) < 40; i += 1 {
		from := todo[i]
		if len(from.path) == 3 {
			continue
		}
		c, p, _ := tape.children(r, from.at, context.temp_allocator)
		if p != .Found {
			continue
		}
		seen := make([dynamic]string, context.temp_allocator)
		for place := 0; ; place += 1 {
			key, value, vp := tape.next_child(r, &c, .Group)
			if vp != .Found {
				break
			}
			step: tape.Step = tape.Index(place)
			if named, keyed := member_key(doc, c, key); keyed {
				text := token_text(doc, named)
				if slice.contains(seen[:], text) {
					continue
				}
				append(&seen, text)
				step = tape.Name(text)
			}
			path := slice.concatenate([][]tape.Step{from.path, {step}}, context.temp_allocator)
			append(&todo, Reach{path, value})
		}
	}
	for x in todo[1:] {
		append(&reached, x.path)
	}
	append(&reached, []tape.Step{tape.Name("zz_missing")}, []tape.Step{tape.Index(1 << 20)})
	if doc.nodes[tape.ROOT].kind <= .Plain {
		append(&reached, []tape.Step{})
	}
	// The records the policy gives at `path`, in order, and how they end.
	Want :: struct {
		children: [dynamic][2]tape.Node_Index, // each record's key, `NO_NODE` in an array, and value
		end:      tape.Error,
		given:    bool,
		pending:  bool,
		done:     bool,
	}
	visit :: proc(r: tape.Reader, f: ^tape.Format, src: []u8, at: tape.Node_Index, path: []tape.Step, framing: tape.Framing, dups: tape.Duplicates, w: ^Want) {
		doc := r.doc
		kind := doc.nodes[at].kind
		if len(path) == 0 {
			if kind != (.Array if framing == .Elements else .Object) {
				if dups == .Last {
					w.pending = true
				} else {
					w.end, w.done = tape.Bad_Option{"framing"}, true
				}
				return
			}
			c, _, _ := tape.children(r, at, context.temp_allocator)
			for {
				key, value, vp := tape.next_child(r, &c, .Group)
				if vp != .Found {
					break
				}
				append(&w.children, [2]tape.Node_Index{key, value})
				w.given = true
			}
			return
		}
		#partial switch s in path[0] {
		case tape.Index:
			if kind != .Array {
				return
			}
			c, _, _ := tape.children(r, at, context.temp_allocator)
			for place := 0; ; place += 1 {
				_, value, vp := tape.next_child(r, &c, .Group)
				if vp != .Found {
					return
				}
				if place == int(s) {
					w.pending = false
					visit(r, f, src, value, path[1:], framing, dups, w)
					return
				}
			}
		case tape.Name:
			if kind != .Object {
				return
			}
			c, _, _ := tape.children(r, at, context.temp_allocator)
			for {
				key, value, vp := tape.next_child(r, &c, .Group)
				if vp != .Found || w.done {
					return
				}
				named, _ := member_key(doc, c, key)
				if !tape.key_names(f, src, named, string(s)) {
					continue
				}
				if dups == .Last && w.given {
					head := u8(0)
					if f.bounds != nil {
						head, _ = f.bounds(src, named)
					}
					w.end, w.done = tape.Fault{at = named.lo - u64(head), kind = .Duplicate_Key}, true
					return
				}
				w.pending = false
				visit(r, f, src, value, path[1:], framing, dups, w)
				if dups == .First {
					return
				}
			}
		}
	}
	for path in reached {
		for framing in ([]tape.Framing{.Elements, .Members}) {
			got, end := records_of(reads, f, src, opts, framing, path, whole)
			defer free_got(got)
			want := Want{children = make([dynamic][2]tape.Node_Index, context.temp_allocator)}
			visit(r, f, src, tape.ROOT, path, framing, dups, &want)
			if !want.done && want.pending {
				want.end = tape.Bad_Option{"framing"}
			}
			ok := len(got) == len(want.children) && same_refusal(end, want.end)
			if !testing.expectf(t, ok, "%s %v: records at %v %v under %v: %d records ending %v, want %d ending %v", name, f.name, path, framing, dups, len(got), end, len(want.children), want.end) {
				continue
			}
			read += int(len(want.children) > 0)
			for kv, k in want.children {
				g := got[k]
				key, value := kv[0], kv[1]
				node := doc.nodes[value]
				lo, hi := node.lo, node.lo + u64(node.n)
				if node.kind > .Plain {
					if f.close_end != nil {
						hi, _ = f.close_end(doc, value)
					}
				} else if f.bounds != nil {
					head, tail := f.bounds(src, node)
					lo, hi = lo - u64(head), hi + u64(tail)
				}
				for fact in tape.facts_of(doc, value) {
					if fact.kind == .Tag || fact.kind == .Tag_Number {
						lo = min(lo, fact.lo)
					}
				}
				want_doc := strings.builder_make(context.temp_allocator)
				render_node(&want_doc, doc, int(value))
				ok = g.lo == lo && g.hi == hi && render_doc(&g.doc) == strings.to_string(want_doc)
				ok &&= key == tape.NO_NODE || g.key.lo == doc.nodes[key].lo && g.key.n == doc.nodes[key].n
				testing.expectf(t, ok, "%s %v: records at %v %v under %v: record %d %v..%v %s, child %v..%v %s", name, f.name, path, framing, dups, k, g.lo, g.hi, render_doc(&g.doc), lo, hi, strings.to_string(want_doc))
			}
		}
	}
	return
}
