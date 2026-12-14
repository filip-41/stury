// The laws every format's reads keep, over its `tape.Reads` and format handle: shared document comparison, refusal
// agreement, fact agreement, rendering, mutation, parallel builds, and budgets.
package testkit

import "base:runtime"
import "core:fmt"
import "core:math/rand"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"
import "stury:lib/core/tape"

// Whether node `f` of `whole` and node `p` of `part` are the same value of the text.
@(private)
same_value :: proc(whole: ^tape.Document, f: tape.Node_Index, part: ^tape.Document, p: tape.Node_Index) -> bool {
	if f == tape.NO_NODE || p == tape.NO_NODE {
		return f == p
	}
	x, y := whole.nodes[f], part.nodes[p]
	return x.lo == y.lo && x.kind == y.kind && x.role == y.role && (x.kind > .Plain || x.n == y.n)
}

// Whether two errors of reads of one text are the same: the same fault at the same byte, or the same other error.
same_refusal :: proc(a, b: tape.Error) -> bool {
	x, x_fault := a.(tape.Fault)
	y, y_fault := b.(tape.Fault)
	if x_fault || y_fault {
		return x_fault && y_fault && x.at == y.at && x.kind == y.kind && x.detail == y.detail
	}
	return a == b
}

// Whether every read of `src` that checks the whole text refuses it with the fault `want`, which a build gave.
// Returns false after reporting the first that does not.
reads_refuse :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, want: tape.Error, name: string, loc := #caller_location) -> bool {
	same := true
	check :: proc(t: ^testing.T, same: ^bool, what: string, got, want: tape.Error, src: []u8, name: string, loc: runtime.Source_Code_Location) {
		same^ &&= testing.expectf(t, same_refusal(got, want), "%s %q: %s refuses with %v, build with %v", name, src, what, got, want, loc = loc)
	}
	check(t, &same, "validate", reads.validate(f, src, opts, context.allocator), want, src, name, loc)
	dup_fault := false
	if wf, ok := want.(tape.Fault); ok && wf.kind == .Duplicate_Key {
		dup_fault = true
	}
	if !dup_fault {
		for dups in ([]tape.Duplicates{.Last, .First}) {
			find_opts := opts
			find_opts.dups = dups
			_, ferr := reads.find(f, src, {tape.Name("a"), tape.Index(-1)}, {}, find_opts, context.allocator)
			check(t, &same, "find", ferr, want, src, name, loc)
		}
	}
	_, ferr := reads.find(f, src, {}, {}, opts, context.allocator)
	check(t, &same, "find of the root", ferr, want, src, name, loc)
	d, _ := tape.demand_of({{tape.All{}}, {tape.Name("a")}})
	defer tape.destroy(&d)
	r, serr := reads.scan(f, src, &d, {}, opts, context.allocator)
	tape.destroy(&r)
	check(t, &same, "scan", serr, want, src, name, loc)
	return same
}

// Checks the facts a scan kept with its nodes against the build's: each kept fact is the build's fact of the same
// value, and each fact the build gives a value the scan kept is kept, but a foot of a container the scan kept unread,
// whose insides it passed. A stopped scan read no fact past its stop.
agree_facts :: proc(t: ^testing.T, doc, r: ^tape.Document, name: string, loc := #caller_location) {
	// A container may start where its first child does, as a delimited record starts at its first cell.
	Key :: struct {
		lo:   u64,
		role: tape.Role,
		kind: tape.Kind,
	}
	// The root is known by its place, as a markup document's root starts where its root element's value does. A key of
	// more than one node, as each reference to a markup entity reads its text anew, names `NO_NODE`.
	whole := make(map[Key]tape.Node_Index, context.temp_allocator)
	for node, i in doc.nodes[1:] {
		k := Key{node.lo, node.role, node.kind}
		whole[k] = tape.NO_NODE if k in whole else tape.Node_Index(i + 1)
	}
	same_fact :: proc(g, f: tape.Fact) -> bool {
		return g.lo == f.lo && g.kind == f.kind && (f.kind != .Namespace || g.spelling == f.spelling)
	}
	// Whether a node of the build known by `key` holds fact `f`.
	some_has :: proc(doc: ^tape.Document, key: Key, f: tape.Fact) -> bool {
		for g in doc.facts {
			node := doc.nodes[g.node]
			if g.node != tape.ROOT && same_fact(g, f) && (Key{node.lo, node.role, node.kind}) == key {
				return true
			}
		}
		return false
	}
	whole_of :: proc(whole: map[Key]tape.Node_Index, r: ^tape.Document, i: tape.Node_Index) -> (tape.Node_Index, bool) {
		if i == tape.ROOT {
			return tape.ROOT, true
		}
		node := r.nodes[i]
		return whole[{node.lo, node.role, node.kind}]
	}
	has :: proc(facts: []tape.Fact, node: tape.Node_Index, f: tape.Fact) -> bool {
		for g in facts {
			if g.node == node && same_fact(g, f) {
				return true
			}
		}
		return false
	}
	for f in r.facts {
		node := r.nodes[f.node]
		at, ok := whole_of(whole, r, f.node)
		held := has(doc.facts, at, f) if at != tape.NO_NODE else some_has(doc, {node.lo, node.role, node.kind}, f)
		testing.expectf(t, ok && held, "%s: scan fact %v on %v is not the build's", name, f, node, loc = loc)
	}
	if .Stopped in r.flags {
		return
	}
	kept := make(map[tape.Node_Index]tape.Node_Index, context.temp_allocator)
	for i in 0 ..< len(r.nodes) {
		if at, ok := whole_of(whole, r, tape.Node_Index(i)); ok && at != tape.NO_NODE {
			kept[at] = tape.Node_Index(i)
		}
	}
	for f in doc.facts {
		at, ok := kept[f.node]
		if !ok {
			continue
		}
		node := r.nodes[at]
		unread := node.kind >= .Array && node.n == 1 && node.spelling & tape.CONTAINER_PARTIAL != 0
		if f.kind == .Comment_Foot && unread {
			continue
		}
		testing.expectf(t, has(r.facts, at, f), "%s: build fact %v of kept %v is not the scan's", name, f, node, loc = loc)
	}
}

// Writes node `i` of `doc` and its kept subtree, a partial container marked `~`, and returns the node after it.
render_node :: proc(b: ^strings.Builder, doc: ^tape.Document, i: int) -> int {
	n := doc.nodes[i]
	if n.kind <= .Plain {
		text := string(tape.span_bytes(doc, n.lo, n.n))
		if n.kind == .String && n.spelling & tape.SPELLING_QUOTED != 0 {
			fmt.sbprintf(b, `"%s"`, text)
		} else {
			strings.write_string(b, text)
		}
		return i + 1
	}
	if n.spelling & tape.CONTAINER_PARTIAL != 0 {
		strings.write_byte(b, '~')
	}
	strings.write_byte(b, '[' if n.kind == .Array else '{')
	j := i + 1
	for first := true; j < i + int(n.n); first = false {
		if !first {
			strings.write_byte(b, ',')
		}
		if doc.nodes[j].role == .Key {
			j = render_node(b, doc, j)
			strings.write_byte(b, ':')
		}
		j = render_node(b, doc, j)
	}
	strings.write_byte(b, ']' if n.kind == .Array else '}')
	return j
}

render_answers :: proc(doc: ^tape.Document) -> string {
	b := strings.builder_make(context.temp_allocator)
	for path := 0; doc.partial != nil && path + 1 < len(doc.partial.starts); path += 1 {
		for k := 0; ; k += 1 {
			node, p, ok := tape.answer({doc = doc}, path, k)
			if !ok {
				break
			}
			if len(b.buf) > 0 {
				strings.write_byte(&b, ' ')
			}
			fmt.sbprintf(&b, "%d=", path)
			if p == .Found {
				render_node(&b, doc, int(node))
			} else {
				fmt.sbprintf(&b, "%v", p)
			}
		}
	}
	return strings.to_string(b)
}

render_doc :: proc(doc: ^tape.Document) -> string {
	b := strings.builder_make(context.temp_allocator)
	if len(doc.nodes) > 0 {
		render_node(&b, doc, 0)
	}
	return strings.to_string(b)
}

// Whether two reads of one text gave the same document: its lists, flags, spans and partial lists, a document that holds
// the bytes it keeps reading as one that borrows the text.
same_documents :: proc(a, b: tape.Document) -> bool {
	a, b := a, b
	same :: proc(x, y: []$T) -> bool {
		return mem.compare(slice.to_bytes(x), slice.to_bytes(y)) == 0
	}
	// A read of a text in pieces may hold the bytes it keeps, whose text a whole read borrows;
	// `.Mapped_Nodes` is a backing-storage flag (`nodes_reserve` vs heap) and not a document difference.
	backing := tape.Doc_Flags{.Held, .Owns_Src, .Mapped_Nodes}
	if !same(a.nodes, b.nodes) || !same(a.facts, b.facts) || !same(a.counts, b.counts) || a.flags - backing != b.flags - backing {
		return false
	}
	if a.root_close != b.root_close || a.present != b.present {
		return false
	}
	for n in a.nodes {
		if n.kind <= .Plain && n.n > 0 && string(tape.span_bytes(&a, n.lo, n.n)) != string(tape.span_bytes(&b, n.lo, n.n)) {
			return false
		}
	}
	for f in a.facts {
		if f.n > 0 && string(tape.span_bytes(&a, f.lo, f.n)) != string(tape.span_bytes(&b, f.lo, f.n)) {
			return false
		}
	}
	atags := a.ext.tag_numbers if a.ext != nil else nil
	btags := b.ext.tag_numbers if b.ext != nil else nil
	if !same(atags, btags) {
		return false
	}
	ax, bx: tape.Tabular_Ext
	aok, bok: bool
	if a.ext != nil {
		ax, aok = a.ext.format.(tape.Tabular_Ext)
	}
	if b.ext != nil {
		bx, bok = b.ext.format.(tape.Tabular_Ext)
	}
	if aok != bok {
		return false
	}
	if aok && (!same(ax.tables, bx.tables) || !same(ax.slots, bx.slots) || ax.dups != bx.dups || ax.options != bx.options) {
		return false
	}
	if (a.partial == nil) != (b.partial == nil) {
		return false
	}
	if a.partial == nil {
		return true
	}
	x, y := a.partial, b.partial
	return same(x.answers, y.answers) && same(x.starts, y.starts) && same(x.kept, y.kept) && same(x.missing, y.missing) && same(x.names, y.names) && x.dups == y.dups
}

// Whether two builds of one text gave the same document over the same bytes.
@(private = "file")
same_build :: proc(a, b: tape.Document) -> bool {
	return same_documents(a, b) && a.flags - {.Mapped_Nodes} == b.flags - {.Mapped_Nodes} && a.partial == nil && b.partial == nil && raw_data(a.src) == raw_data(b.src)
}

// Returns a copy of `src` with one random mutation: a byte replaced from `alphabet` (or random byte when empty),
// a byte dropped, a byte inserted, or a random tail truncated.
mutate :: proc(src: []u8, alphabet := "", allocator := context.temp_allocator) -> []u8 {
	out := make([dynamic]u8, len(src), allocator)
	copy(out[:], src)
	pick :: proc(alphabet: string) -> u8 {
		return alphabet[rand.int_max(len(alphabet))] if len(alphabet) > 0 else u8(rand.int_max(256))
	}
	if len(out) == 0 {
		append(&out, pick(alphabet))
		return out[:]
	}
	at := rand.int_max(len(out))
	switch rand.int_max(4) {
	case 0:
		out[at] = pick(alphabet)
	case 1:
		ordered_remove(&out, at)
	case 2:
		inject_at(&out, at, pick(alphabet))
	case 3:
		resize(&out, at)
	}
	return out[:]
}

// Whether the build of `src` on `runner` gives the precomputed one-thread document `want` and error `werr`.
threads_agree_against :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, runner: ^tape.Runner, want: tape.Document, werr: tape.Error, name: string, loc := #caller_location) -> bool {
	wide := opts
	wide.runner = runner
	got, gerr := reads.build(f, src, wide, context.allocator)
	defer tape.destroy(&got)
	if same_refusal(gerr, werr) && same_build(got, want) {
		return true
	}
	return testing.expectf(t, false, "%s %v %v on %d threads: %v, one thread %v (%d and %d nodes)", name, f.name, opts, runner.threads, gerr, werr, len(got.nodes), len(want.nodes), loc = loc)
}

// Whether the build of `src` on `runner` gives the document and error of the build on one thread, and whether that
// build gave a document.
threads_agree :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, runner: ^tape.Runner, name: string, loc := #caller_location) -> (ok, built: bool) {
	want, werr := reads.build(f, src, opts, context.allocator)
	defer tape.destroy(&want)
	ok = threads_agree_against(t, reads, f, src, opts, runner, want, werr, name, loc)
	return ok, werr == nil
}

// Whether the build of `src` on `runner` under a memory budget in `opts` gives the precomputed unbudgeted one-thread
// document `want` and error `werr`, or the refusal of the budget.
threads_fit_against :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, runner: ^tape.Runner, want: tape.Document, werr: tape.Error, name: string, loc := #caller_location) -> bool {
	wide := opts
	wide.runner = runner
	got, gerr := reads.build(f, src, wide, context.allocator)
	defer tape.destroy(&got)
	if refused, is_exceeded := gerr.(tape.Exceeded); is_exceeded && refused.kind == .Memory {
		return true
	}
	if same_refusal(gerr, werr) && same_build(got, want) {
		return true
	}
	return testing.expectf(t, false, "%s %v %v on %d threads: %v, one thread %v (%d and %d nodes)", name, f.name, opts, runner.threads, gerr, werr, len(got.nodes), len(want.nodes), loc = loc)
}

// Whether the build of `src` on `runner` under a memory budget in `opts` gives the document and error of the build on one
// thread with no budget, or the refusal of the budget, which a build that counts its parts' blocks may give. It never
// gives another document.
threads_fit :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, runner: ^tape.Runner, name: string, loc := #caller_location) -> bool {
	free := opts
	free.budget.memory = 0
	want, werr := reads.build(f, src, free, context.allocator)
	defer tape.destroy(&want)
	return threads_fit_against(t, reads, f, src, opts, runner, want, werr, name, loc)
}

// Sweeps memory budgets on `src` across `runners`: bisects the least budget that builds `src`, then checks `threads_fit`
// over a geometric sweep and around the least budget.
threads_fit_budget_sweep :: proc(
	t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, base_opts: tape.Options,
	runners: []^tape.Runner, allow_unbuilt: bool, name: string, loc := #caller_location,
) -> bool {
	builds :: proc(reads: ^tape.Reads, f: ^tape.Format, src: []u8, base_opts: tape.Options, memory: u64) -> bool {
		o := base_opts
		o.budget.memory = memory
		doc, err := reads.build(f, src, o, context.allocator)
		tape.destroy(&doc)
		return err == nil
	}
	free := base_opts
	free.budget.memory = 0
	want, werr := reads.build(f, src, free, context.allocator)
	defer tape.destroy(&want)
	least := u64(0)
	// A text refused with no memory budget cannot build under any finite budget either.
	if werr == nil {
		hi := u64(max(len(src), 1))
		limit := 8 * hi
		built := builds(reads, f, src, base_opts, hi)
		for !built && hi < limit {
			hi *= 2
			built = builds(reads, f, src, base_opts, hi)
		}
		if built {
			lo := u64(0)
			for hi - lo > 1 {
				mid := lo + (hi - lo) / 2
				if builds(reads, f, src, base_opts, mid) {
					hi = mid
				} else {
					lo = mid
				}
			}
			least = hi
		}
	}
	testing.expectf(t, least != 0 || allow_unbuilt, "%s: no budget up to eight times the text builds it", name, loc = loc)
	for memory := u64(1); memory < 8 * u64(max(len(src), 1)); memory += 1 + memory / 5 {
		if !sampled(8) {
			continue
		}
		o := base_opts
		o.budget.memory = memory
		for runner in runners {
			if !threads_fit_against(t, reads, f, src, o, runner, want, werr, name, loc) {
				return false
			}
		}
	}
	for memory in max(least, 12) - 12 ..= least + 12 {
		if (memory + 1 < least || memory > least + 1) && !sampled(8) {
			continue
		}
		o := base_opts
		o.budget.memory = memory
		for runner in runners {
			if !threads_fit_against(t, reads, f, src, o, runner, want, werr, name, loc) {
				return false
			}
		}
	}
	return true
}

// Checks that `Budget.steps` counts the `containers` opened by `build`, `scan`, `find`, and `validate` on `src`,
// refusing every budget below `containers` with `Exceeded{.Steps}` and succeeding at `containers` and above.
steps_budget_agree :: proc(
	t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, path: []tape.Step, containers: u64,
	want_lo: u64 = max(u64), loc := #caller_location,
) {
	paths := [][]tape.Step{path}
	demand, derr := tape.demand_of(paths)
	testing.expect(t, derr == nil, loc = loc)
	defer tape.destroy(&demand)
	for steps in u64(1) ..= containers + 1 {
		opts := tape.Options{budget = {steps = steps}}
		over := steps < containers
		doc, err := reads.build(f, src, opts, context.allocator)
		x, exceeded := err.(tape.Exceeded)
		testing.expectf(t, over == (exceeded && x.kind == .Steps), "build, %d steps: %v", steps, err, loc = loc)
		tape.destroy(&doc)
		part, serr := reads.scan(f, src, &demand, {}, opts, context.allocator)
		x, exceeded = serr.(tape.Exceeded)
		testing.expectf(t, over == (exceeded && x.kind == .Steps), "scan, %d steps: %v", steps, serr, loc = loc)
		tape.destroy(&part)
		answer, ferr := reads.find(f, src, path, {}, opts, context.allocator)
		x, exceeded = ferr.(tape.Exceeded)
		testing.expectf(t, over == (exceeded && x.kind == .Steps), "find, %d steps: %v", steps, ferr, loc = loc)
		if want_lo != max(u64) {
			testing.expect(t, over || answer.lo == want_lo, loc = loc)
		}
		verr := reads.validate(f, src, opts, context.allocator)
		x, exceeded = verr.(tape.Exceeded)
		testing.expectf(t, over == (exceeded && x.kind == .Steps), "validate, %d steps: %v", steps, verr, loc = loc)
	}
}

// Verifies `reads.validate` on `runner` returns the same result/fault as on one thread, returning the serial result.
threads_validate_agree :: proc(
	t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, runner: ^tape.Runner,
	name: string, loc := #caller_location,
) -> tape.Error {
	want := reads.validate(f, src, opts, context.allocator)
	wide := opts
	wide.runner = runner
	got := reads.validate(f, src, wide, context.allocator)
	testing.expectf(t, same_refusal(got, want), "%s %v on %d threads validate: %v, one thread %v", name, f.name, runner.threads, got, want, loc = loc)
	return want
}

// Runs `reads.build` on one thread once, then verifies every thread count in `thread_counts` via `serial_runner`
// agrees (or fits under a memory budget when `opts.budget.memory != 0`). Returns `(ok, built, builds_run)`.
parallel_threads_matrix :: proc(
	t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options,
	thread_counts: []int, name: string, loc := #caller_location,
) -> (ok: bool, built: bool, runs: int) {
	if opts.budget.memory != 0 {
		free := opts
		free.budget.memory = 0
		want, werr := reads.build(f, src, free, context.allocator)
		defer tape.destroy(&want)
		for threads in thread_counts {
			r := serial_runner(threads)
			runs += 1
			if !threads_fit_against(t, reads, f, src, opts, &r, want, werr, name, loc) {
				return false, false, runs
			}
		}
		return true, false, runs
	}
	want, werr := reads.build(f, src, opts, context.allocator)
	defer tape.destroy(&want)
	built = werr == nil
	for threads in thread_counts {
		r := serial_runner(threads)
		runs += 1
		if !threads_agree_against(t, reads, f, src, opts, &r, want, werr, name, loc) {
			return false, built, runs
		}
	}
	return true, built, runs
}

// Verifies a parallel build over `src` on `runner` calls `allocator` only on the calling thread (`Caller_Only`),
// builds at least `min_nodes` nodes, and satisfies `threads_fit` across standard memory budgets (`1`, `4096`, `1x`, `4x`, `64x`).
parallel_expect_caller_only :: proc(
	t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, base_opts: tape.Options,
	runner: ^tape.Runner, min_nodes: int, loc := #caller_location,
) -> bool {
	c: Caller_Only
	only := caller_only(&c, context.allocator)
	wide := base_opts
	wide.runner = runner
	doc, err := reads.build(f, src, wide, only)
	ok := testing.expectf(t, err == nil && len(doc.nodes) > min_nodes, "%v caller_only: %v (%d nodes)", f.name, err, len(doc.nodes), loc = loc)
	tape.destroy(&doc)
	if !ok {
		return false
	}
	testing.expect_value(t, c.strays, 0, loc = loc)

	want, werr := reads.build(f, src, base_opts, context.allocator)
	defer tape.destroy(&want)
	for memory in ([?]u64{1, 4096, u64(len(src)), u64(len(src)) * 4, u64(len(src)) * 64}) {
		mopts := base_opts
		mopts.budget.memory = memory
		if !threads_fit_against(t, reads, f, src, mopts, runner, want, werr, "memory", loc) {
			return false
		}
	}
	return true
}

// Verifies a build under `Budget.memory` still dispatches to `runner` (`calls > 0`) for each `opts` in `options`.
parallel_expect_memory_budget_dispatches :: proc(
	t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8,
	options: []tape.Options, threads := 3, loc := #caller_location,
) {
	for opts in options {
		calls := 0
		runner := counting_runner(threads, &calls)
		wide := opts
		wide.runner = &runner
		doc, err := reads.build(f, src, wide, context.allocator)
		defer tape.destroy(&doc)
		testing.expectf(t, err == nil && calls > 0, "%v %v: %v, %d runner calls", f.name, opts.dups, err, calls, loc = loc)
	}
}

// Verifies a parallel build on `serial_runner(threads)` does not silently fall back and double total allocated bytes.
parallel_expect_no_fallback_alloc :: proc(
	t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8,
	threads := 3, max_ratio_tenths := u64(15), label := "no-fallback", loc := #caller_location,
) {
	bytes_of :: proc(reads: ^tape.Reads, f: ^tape.Format, src: []u8, runner: ^tape.Runner) -> u64 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		doc, err := reads.build(f, src, {runner = runner}, mem.tracking_allocator(&track))
		tape.destroy(&doc)
		return u64(track.total_memory_allocated) if err == nil else 0
	}
	r := serial_runner(threads)
	one, many := bytes_of(reads, f, src, nil), bytes_of(reads, f, src, &r)
	testing.expectf(t, one > 0 && many > 0 && many * 10 < one * max_ratio_tenths, "%s: %d bytes on one thread, %d on a runner", label, one, many, loc = loc)
}

// Configuration for `parallel_contract_suite`.
Parallel_Contract :: struct {
	reads:          ^tape.Reads,
	format:         ^tape.Format,
	texts:          [][]u8,
	thread_counts:  []int,
	thread_options: []tape.Options,
	memory_options: []tape.Options,
}

// Runs the shared parallel build contract over `c.texts`: every `thread_options` entry agrees across `thread_counts`,
// and every `memory_options` entry fits across `thread_counts`.
parallel_contract_suite :: proc(t: ^testing.T, c: Parallel_Contract, loc := #caller_location) -> bool {
	for text in c.texts {
		for opts in c.thread_options {
			if ok, _, _ := parallel_threads_matrix(t, c.reads, c.format, text, opts, c.thread_counts, "text", loc); !ok {
				return false
			}
		}
		for opts in c.memory_options {
			if ok, _, _ := parallel_threads_matrix(t, c.reads, c.format, text, opts, c.thread_counts, "memory", loc); !ok {
				return false
			}
		}
	}
	return true
}
