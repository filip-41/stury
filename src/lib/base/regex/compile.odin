package regex

// Compiles a pattern's tree into a program for the backtracking matcher (match.odin), with what the search can skip by:
// the choice of Oniguruma's optimizer (optimize.odin), a literal that every match starts with, and the bytes that a
// match starts with.

import "core:mem"
import "core:slice"
import "core:strings"
import "stury:lib/base/kernel"

@(private)
Compiler :: struct {
	insts:      [dynamic]Inst,
	bytes:      [dynamic]byte,
	classes:    [dynamic]^Class,
	refs:       [dynamic][]int,
	groups:     []^Node, // the group nodes, indexed by group number
	referenced: []bool, // by group number: true when a backreference or condition reads it
	undone:     []bool, // by group number: the match undoes its bounds as it backs past them (`mark_undone`), nil for all
	looking:    int, // the number of look-arounds being emitted, nested
	loops:      [dynamic][2]i32, // `Visited.loops`
	loop_of:    [dynamic]i32, // under ECMA, per instruction: the index into `loops` of its loop, -1 for none
	loop:       int, // the index into `loops` of the loop being emitted, -1 for none
	counters:   [dynamic]Counter, // `Visited.counters`
	counter_of: [dynamic]i32, // under ECMA, per instruction: the index into `counters` of its counter loop, -1 for none
	counter:    int, // the counter loop being emitted, -1 for none
	looped:     [dynamic]^Node, // the ECMA repeats that run as counter loops, which a repeat around them emits again
	tuned:      int, // the highest group number Oniguruma's tune_tree has reached by now, as `fixed_length` reads it
	slots:      int,
	err:        string,
	called:     []bool, // by group number: a call reaches it, so it is a subroutine (nil when no calls)
	recursive:  []bool, // by group number: its body calls itself (nil when no calls)
	addr:       []int, // by group number: a called group's first instruction, -1 until emitted (nil when no calls)
	ecma:       bool, // set under ECMA: no Rep in a look-around, an empty iteration fails
	leftwards:  bool, // emitting an ECMA look-behind's body, which matches leftwards from where the look-behind is
	in_behind:  bool, // emitting an Oniguruma look-behind's body, whose nested look-behinds are already tuned
	// a repeat of more than one iteration, which an ECMA search that reads no bounds counts (`counting_of`)
	counted:      bool,
	inner_target: ^Node, // first node of the selected inner literal run (compile-time ReverseInner)
	inner_pc:     i32, // instruction pc recorded when `inner_target` is emitted
}

// Compiles `pattern` under `syntax` and `flags`, or returns why not: `.Syntax` with Oniguruma's message for a pattern
// it refuses, `.Memory` where an allocator failed or a program passed its capacity. The program, what it was built from
// and any message are allocated from `allocator`, which is meant to be an arena that the caller frees whole. With
// `automaton` the automaton that answers whether there is a match is built too, which is worth it for a regex that
// searches more than a few short texts. With `spans` the two automata that find where a match ends and starts are built
// too, which is worth it for a regex whose searches read bounds. Building them takes working memory from `scratch` and
// frees it before returning.
@(require_results)
compile :: proc(
	pattern: string,
	syntax: Syntax,
	flags: Flags,
	allocator, scratch: mem.Allocator,
	automaton := true,
	spans := false,
) -> (
	re: Regex,
	err: Error,
) {
	spare, spare_scratch: [SPARE_BYTES]byte = ---, ---
	out := Gate{inner = allocator, spare = spare[:]}
	tmp := Gate{inner = scratch, spare = spare_scratch[:]}
	src, compile_syntax := pattern, syntax
	translated: strings.Builder
	if syntax == .I_Regexp || syntax == .I_Regexp_Anchored {
		if flags != {} {
			return {}, {.Syntax, "i-regexp takes no other flag"}
		}
		strings.builder_init_len_cap(&translated, 0, len(pattern) + 16, gate_allocator(&tmp))
		if tmp.failed || !translate_iregexp(pattern, syntax == .I_Regexp_Anchored, &translated) {
			strings.builder_destroy(&translated)
			return {}, MEMORY_OUT if tmp.failed else {.Syntax, "invalid i-regexp"}
		}
		src, compile_syntax = strings.to_string(translated), .Oniguruma
	}
	message: string
	ok: bool
	re, message, ok = program(src, compile_syntax, flags, gate_allocator(&out), gate_allocator(&tmp))
	strings.builder_destroy(&translated)
	if ok && message == "" && automaton {
		re.dfa, re.automaton_tried = build_dfa(&re, spans, &out, &tmp), true
	}
	switch {
	case !ok || out.failed || tmp.failed || message == MEMORY_ERROR:
		return {}, MEMORY_OUT
	case message != "":
		return {}, {.Syntax, message}
	}
	return re, {}
}

// Builds the automaton that `compile` under `automaton = false` left out, into `allocator`, with working memory from
// `scratch` that it frees before returning. `re.dfa` stays nil for a program the automaton does not run or past a cap.
// False when an allocation failed, leaving `re` as it was.
@(require_results)
build_automaton :: proc(re: ^Regex, allocator, scratch: mem.Allocator) -> bool {
	spare, spare_scratch: [SPARE_BYTES]byte = ---, ---
	out := Gate{inner = allocator, spare = spare[:]}
	tmp := Gate{inner = scratch, spare = spare_scratch[:]}
	dfa := build_dfa(re, false, &out, &tmp)
	if out.failed || tmp.failed { return false }
	re.dfa, re.automaton_tried = dfa, true
	return true
}

// What `compile` returns for `pattern`, with no automaton, the program freed. A message is allocated from `allocator`.
// The program is built in `scratch`.
@(require_results)
refusal :: proc(pattern: string, syntax: Syntax, flags: Flags, allocator, scratch: mem.Allocator) -> (err: Error) {
	if scratch.procedure == nil {
		return MEMORY_OUT
	}
	initial: [4096]byte = ---
	arena: Scratch_Arena
	scratch_arena_init(&arena, scratch, block_size = 4096, initial = initial[:])
	defer scratch_arena_destroy(&arena)
	arena_alloc := scratch_arena_allocator(&arena)
	_, err = compile(pattern, syntax, flags, arena_alloc, arena_alloc, automaton = false)
	if err.kind != .Memory && err.message != "" {
		if allocator.procedure == nil {
			return MEMORY_OUT
		}
		message, cloned := strings.clone(err.message, allocator)
		if cloned != nil || len(message) != len(err.message) {
			return MEMORY_OUT
		}
		err.message = message
	}
	return
}

// Builds the program of `compile`, without the automaton. Returns `ok` false on allocator failure.
@(private = "file", require_results)
program :: proc(
	pattern: string,
	syntax: Syntax,
	flags: Flags,
	allocator: mem.Allocator,
	scratch: mem.Allocator,
) -> (
	re: Regex,
	err: string,
	ok: bool,
) {
	context.allocator = allocator
	if syntax == .Ecma && flags != {} {
		return {}, "ecma takes no other flag", true
	}
	options := Options{flags = flags, ecma = syntax == .Ecma}
	pat: Pattern
	if pat, err = parse(pattern, options); err != "" {
		return {}, err, true
	}
	names := pat.names
	root := expand_folds(pat.root)
	gate_ok() or_return
	c := Compiler{
		slots      = 2 * len(names),
		groups     = pat.groups,
		referenced = pat.referenced,
		ecma       = options.ecma,
		loop       = -1,
		counter    = -1,
		inner_pc   = -1,
	}
	if pat.has_calls {
		c.called = gate_make([]bool, len(names)) or_return
		c.recursive = gate_make([]bool, len(names)) or_return
		if err = check_calls(root, c.groups, c.called, c.recursive); err != "" {
			return {}, err, true
		}
		c.addr = gate_make([]int, len(names)) or_return
		slice.fill(c.addr, -1)
	} else if !options.ecma {
		c.undone = gate_make([]bool, len(c.referenced)) or_return
		copy(c.undone, c.referenced)
		mark_undone(root, c.undone, false)
	}
	for g in 1 ..< len(names) {
		c.groups[g].used = c.referenced[g] || (c.called != nil && c.called[g])
	}
	like_onig := false
	for co in pat.callouts {
		if co.kind == .Error || co.kind == .Total_Count {
			like_onig = true
			break
		}
	}
	h := gate_new(Search_Opt) or_return
	if !like_onig {
		prefix: [dynamic]byte
		if literal_prefix(root, &prefix); len(prefix) > 0 {
			h.kind, h.exact = .Exact, string(prefix[:])
		} else if teddy := build_teddy(root, allocator, scratch); teddy != nil {
			h.kind, h.teddy = .Teddy, teddy
		}
	}
	rev_kind := Reverse_Kind.None
	rev_lit := ""
	if !like_onig && h.kind != .Exact && h.kind != .Teddy {
		rev_kind, rev_lit, c.inner_target = plan_reverse(root, c.called, allocator, scratch)
	}
	emit_program(&c, root, pat.has_calls)
	if c.err != "" {
		return {}, c.err, true
	}
	gate_ok() or_return
	if !like_onig && h.kind == .None {
		if empty, known := first_bytes(root, &h.set); known && !empty {
			h.kind = .Map
		}
	}
	o := new_clone(search_opt(root))
	// A string or map that the optimizer finds at the start of every match is merged into the head. The head skips
	// without windows, so the optimizer's kind and threshold are cleared.
	if o.dist_max == 0 {
		#partial switch o.kind {
		case .Exact:
			if h.kind != .Exact || len(o.exact) > len(h.exact) {
				h.kind, h.exact, h.teddy = .Exact, o.exact, nil
			}
		case .Map:
			if h.kind != .Exact && h.kind != .Teddy {
				h.set = h.set & o.set if h.kind == .Map else o.set
				h.kind = .Map
			}
		}
		o.kind, o.threshold = .None, 0
	}
	for opt in ([2]^Search_Opt{h, o}) {
		if opt.kind == .Map {
			// Upper 128 bytes stay set so SIMD skipping stops at UTF-8 lead bytes (skip.odin).
			opt.lead = kernel.byte_set([4]u64{opt.set[0], opt.set[1], max(u64), max(u64)})
		}
	}
	rev_plan: ^Reverse_Plan
	if rev_kind != .None && h.kind != .Exact && h.kind != .Teddy {
		valid := true
		if rev_kind == .Suffix && len(rev_lit) < (1 if h.kind == .None else 2) {
			valid = false
		} else if rev_kind == .Inner && (c.inner_pc < 0 || int(c.inner_pc) >= len(c.insts) || c.insts[c.inner_pc].op != .Str) {
			valid = false
		}
		if valid {
			rev_plan = new_clone(Reverse_Plan{kind = rev_kind, lit = rev_lit, inner_pc = c.inner_pc})
		}
	}
	re = {
		insts    = c.insts[:],
		bytes    = string(c.bytes[:]),
		classes  = c.classes[:],
		refs     = c.refs[:],
		callouts = pat.callouts,
		names    = names,
		slots    = c.slots,
		opt      = o,
		head     = h,
		reverse  = rev_plan,
	}
	re.narrowed = o.kind != .None || o.anchored || o.end != .None
	for ins in re.insts {
		if ins.op >= .Call {
			re.calls_or_limits = true
			break
		}
	}
	re.ecma, re.linear = options.ecma, linear_ops(re.insts, options.ecma, re.opt.anchored)
	re.longest, re.not_empty = flags.longest, flags.not_empty
	if options.ecma && c.counted {
		re.counting = counting_of(re.insts)
	}
	if re.linear {
		v := gate_new(Visited) or_return
		re.visited = v
		if options.ecma {
			v.owner = look_owners(re.insts)
		}
		if len(c.loops) > 0 || len(c.counters) > 0 {
			v.loops, v.loop_of = c.loops[:], c.loop_of[:]
			v.block = gate_make([]int, len(re.insts)) or_return
			for l, pc in v.loop_of {
				v.block[pc] = 1
				for k := l; k >= 0; k = v.loops[k][1] {
					v.block[pc] += 1
				}
			}
			if len(c.counters) > 0 {
				v.counters, v.counter_of = c.counters[:], c.counter_of[:]
			} else {
				v.rows = gate_make([]int, len(re.insts) + 1) or_return
				lay_out_rows(v, v.rows, nil)
			}
		}
	}
	return re, "", gate_ok()
}

// Marks the groups whose bounds Oniguruma pushes (its backtrack_mem), so that the match undoes them as it backs past:
// those within an alternative, a condition's branch, a negative look, an absent operator or a repeat of no fixed count.
// The MEM_START and MEM_END of every other group write its bounds in place, and the bounds a failed try wrote stay.
@(private = "file")
mark_undone :: proc(n: ^Node, undone: []bool, within: bool) {
	within := within
	#partial switch n.kind {
	case .Alt, .Cond, .Absent:
		within = true
	case .Look:
		within ||= n.look == .Not_Ahead || n.look == .Not_Behind
	case .Repeat:
		within ||= n.min != n.max
	case .Group:
		undone[n.group] ||= within
	}
	for k in n.kids {
		mark_undone(k, undone, within)
	}
}
