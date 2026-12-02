// `compare`: whether each of two descriptions takes every value the other takes, with a witness when not, and the
// keyword changes between them. Each side keeps the check plans it compiles for its nodes.
package schema

import "base:runtime"
import "core:mem"
import "core:slice"
import "stury:lib/core/tape"
import "stury:lib/ops/write"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

Verdict :: enum u8 { Yes, No, Unknown }

Inclusion :: struct {
	verdict: Verdict,
	witness: tape.Document, // under `.No`, a value one side takes and the other refuses, else no nodes. Freed with the comparison.
	reason:  string,
}

Effect :: enum u8 { None, Widens, Narrows, Both, Unknown }

Change :: struct {
	path:    []tape.Step,
	keyword: string,
	old:     Maybe(rules.Value),
	new:     Maybe(rules.Value),
	effect:  Effect,
}

Compare_Options :: struct {
	format_assert: bool,
}

Comparison :: struct {
	old_in_new: Inclusion,
	new_in_old: Inclusion,
	changes:    []Change,
	truncated:  bool,
	arena:      ^mem.Dynamic_Arena, // on the heap, since the witnesses' `allocator` points at it
}

comparison_destroy :: proc(c: ^Comparison) {
	if c == nil {
		return
	}
	if c.arena != nil {
		backing := c.arena.block_allocator
		mem.dynamic_arena_destroy(c.arena)
		free(c.arena, backing)
	}
	c^ = {}
}

@(private)
MAX_JUDGES :: 64

// `judges` holds nil for a node whose plan cannot compile. A plan is compiled from its node alone, which is sound only
// when the description has no anchors, so with anchors only the root is judged.
@(private)
Side :: struct {
	d:         ^rules.Description,
	judges:    map[rules.Node_Index]^check.Plan,
	plans:     int,
	allocator: runtime.Allocator,
}

// Nil descriptions compare as `.Unknown` both ways. An allocation failure returns no comparison.
@(require_results)
compare :: proc(old, new: ^rules.Description, opts := Compare_Options{}, allocator := context.allocator) -> (r: Comparison, err: runtime.Allocator_Error) {
	if old == nil || new == nil {
		return {old_in_new = {verdict = .Unknown, reason = "description"}, new_in_old = {verdict = .Unknown, reason = "description"}}, nil
	}
	// The proofs read a refused allocation as a smaller list, which can prove an inclusion that does not hold, so any
	// refusal fails the comparison.
	noted := Noted{backing = allocator}
	r, err = compare_noted(old, new, opts, allocator, {noted_proc, &noted})
	if err == nil && noted.refused {
		comparison_destroy(&r)
		return {}, .Out_Of_Memory
	}
	return
}

// `compare` with its working memory in `inner` and its result in `allocator`. The members' own rules are folded into
// their nodes only when the first pass cannot decide and a side carries such rules, since folding gives every such
// member a node of its own.
@(private = "file")
compare_noted :: proc(old, new: ^rules.Description, opts: Compare_Options, allocator, inner: runtime.Allocator) -> (r: Comparison, err: runtime.Allocator_Error) {
	r = compare_pass(old, new, opts, allocator, inner, false) or_return
	undecided := r.old_in_new.verdict == .Unknown || r.new_in_old.verdict == .Unknown
	if !undecided || !(members_carry_rules(old.objects[:]) || members_carry_rules(new.objects[:])) {
		return
	}
	comparison_destroy(&r)
	return compare_pass(old, new, opts, allocator, inner, true)
}

@(private = "file")
compare_pass :: proc(old, new: ^rules.Description, opts: Compare_Options, allocator, inner: runtime.Allocator, fold: bool) -> (r: Comparison, err: runtime.Allocator_Error) {
	r.arena = runtime.new(mem.Dynamic_Arena, allocator) or_return
	mem.dynamic_arena_init(r.arena, allocator, allocator)
	defer if err != nil {
		comparison_destroy(&r)
	}
	out_alloc := mem.dynamic_arena_allocator(r.arena)

	scratch_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch_arena, inner, inner)
	defer mem.dynamic_arena_destroy(&scratch_arena)
	scratch := mem.dynamic_arena_allocator(&scratch_arena)
	// The proofs and the searches keep what they make until they end, so each direction works in `work`, reset after it.
	work: mem.Dynamic_Arena
	mem.dynamic_arena_init(&work, inner, inner)
	defer mem.dynamic_arena_destroy(&work)

	old_on := asserting(old, opts.format_assert, scratch)
	new_on := asserting(new, opts.format_assert, scratch)
	if fold {
		old_on = folded(old_on, scratch) or_return
		new_on = folded(new_on, scratch) or_return
	}

	a := Side{d = &old_on, allocator = inner}
	b := Side{d = &new_on, allocator = inner}
	defer side_destroy(&a)
	defer side_destroy(&b)
	a.judges = make(map[rules.Node_Index]^check.Plan, 8, inner) or_return
	b.judges = make(map[rules.Node_Index]^check.Plan, 8, inner) or_return

	r.old_in_new = inclusion(&a, &b, out_alloc, &work, inner) or_return
	r.new_in_old = inclusion(&b, &a, out_alloc, &work, inner) or_return
	r.changes, r.truncated = changes_of(&a, &b, out_alloc, mem.dynamic_arena_allocator(&work), inner)
	return
}

@(private = "file")
members_carry_rules ::proc(objects: []rules.Object) -> bool {
	for &o in objects {
		for &m in o.members {
			if m.rules != {} {
				return true
			}
		}
	}
	return false
}

// `d` with each member's own rules merged into a copy of its node, so the proofs see them as node rules. A member whose
// rules clash with its node's keeps them, and the proof names that member as the reason it cannot decide. The copies
// live in `scratch`, which also holds the nodes and objects the result shares with `d`.
@(private = "file")
folded ::proc(d: rules.Description, scratch: runtime.Allocator) -> (out: rules.Description, err: runtime.Allocator_Error) {
	out = d
	out.nodes = slice.clone_to_dynamic(d.nodes[:], scratch) or_return
	out.objects = slice.clone_to_dynamic(d.objects[:], scratch) or_return
	for &o in out.objects {
		o.members = slice.clone(o.members, scratch) or_return
		for &m in o.members {
			if m.rules == {} || m.node == rules.NONE || int(m.node) >= len(d.nodes) {
				continue
			}
			node := out.nodes[m.node]
			merged, clash := rules.merged(&node, m.rules)
			if clash != "" {
				continue
			}
			node.rules = merged
			append(&out.nodes, node) or_return
			m.node, m.rules = rules.Node_Index(len(out.nodes) - 1), {}
		}
	}
	return
}

@(private = "file")
side_destroy ::proc(s: ^Side) {
	for _, j in s.judges {
		if j != nil {
			check.plan_destroy(j)
			free(j, s.allocator)
		}
	}
	delete(s.judges)
}

// A reason names a keyword or a member, never text of `work`, which is reset on return.
@(private = "file")
inclusion :: proc(from, to: ^Side, out_alloc: runtime.Allocator, work: ^mem.Dynamic_Arena, backing: runtime.Allocator) -> (Inclusion, runtime.Allocator_Error) {
	defer mem.dynamic_arena_reset(work)
	scratch := mem.dynamic_arena_allocator(work)

	p := prover_of(from, to, scratch, backing)
	defer prover_destroy(&p)
	if included(&p, {from.d.root}, {to.d.root}, 0) && !p.exhausted {
		return {verdict = .Yes}, nil
	}
	witness, found, searched_out := refute(from, to, p.foci[:], scratch, backing)
	if !found {
		return {verdict = .Unknown, reason = p.why if p.why != "" else ("search" if searched_out else "")}, nil
	}
	// `confirmed` spelled the witness already, so only an allocation can fail here.
	made, ok := value_document(witness, scratch)
	if !ok {
		return {}, .Out_Of_Memory
	}
	doc, cerr := tape.clone_document(&made, out_alloc)
	return {verdict = .No, witness = doc}, cerr
}

@(private)
judge_of :: proc(s: ^Side, n: rules.Node_Index) -> ^check.Plan {
	if j, found := s.judges[n]; found {
		return j
	}
	if (n != s.d.root && len(s.d.anchors) > 0) || s.plans >= MAX_JUDGES {
		return nil
	}
	root := s.d.root
	s.d.root = n
	defer s.d.root = root
	j, aerr := new(check.Plan, s.allocator)
	if aerr != nil {
		return nil
	}
	plan, cerr := check.compile(s.d, s.allocator)
	if cerr.kind != .None {
		free(j, s.allocator)
		s.judges[n] = nil
		return nil
	}
	j^ = plan
	if _, ierr := map_insert(&s.judges, n, j); ierr != nil {
		check.plan_destroy(j)
		free(j, s.allocator)
		return nil
	}
	s.plans += 1
	return j
}

// The failures that say a check could not run, not that the value is refused.
@(private = "file")
NOT_JUDGED :: rules.Failures{.Pattern_Undecided, .Exceeded, .Walk, .No_Memory, .Bad_Option, .Unsupported}

// Whether every node of `nodes` takes `doc`, and whether each check could run.
@(private)
accepts_doc :: proc(s: ^Side, nodes: []rules.Node_Index, doc: ^tape.Document, scratch: runtime.Allocator) -> (bool, bool) {
	for n in nodes {
		j := judge_of(s, n)
		if j == nil {
			return false, false
		}
		res := check.check_document(doc, j, {}, nil, scratch)
		ok, judged := res.valid, res.err.kind not_in NOT_JUDGED
		check.result_destroy(&res)
		if !ok {
			return false, judged
		}
	}
	return true, true
}

@(private)
accepts_value :: proc(s: ^Side, nodes: []rules.Node_Index, v: rules.Value, scratch: runtime.Allocator) -> (bool, bool) {
	tt: write.Token_Tape
	doc, ok := value_to_tape(v, &tt, scratch)
	if !ok {
		return false, false
	}
	defer write.token_tape_drop(&tt)
	return accepts_doc(s, nodes, &doc, scratch)
}
