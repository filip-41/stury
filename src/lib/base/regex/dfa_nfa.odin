#+private
package regex

// Program-to-item lowering and epsilon-closure for the automaton builder.

import "base:intrinsics"
import "core:slice"
import "core:unicode/utf8"

@(private = "file")
DFA_MAX_LOOKS :: 8 // leading look-aheads, each a component of the product's states

// The atom of an item that is the program's Match, which no character test accepts.
MATCH_ITEM :: -1

Item :: struct {
	pc, atom: i32, // instruction and atom id (or MATCH_ITEM)
}

// The at-most-two threads after a reading item reads its character.
After :: struct {
	vals: [2]u32,
	len:  u8,
}

// A look-ahead the program begins with. The product runs an automaton of its body from the text's start.
@(private = "file")
Leading_Look :: struct {
	body:     i32, // the body's first instruction
	negative: bool,
}

Builder :: struct {
	using atoms_ctx: Atoms,
	base:            []i32, // each instruction's first item, -1 for none
	items:           [dynamic]Item,
	after:           []After, // each reading item's threads after it reads
	// The items a thread at an instruction reaches before the next character, keyed by the instruction and the classes
	// on either side. Match is one of the items.
	closures:        map[u32][]u32,
	lines:           bool, // the program has `^` or `$` of a line
	word:            bool, // the program has `\b` or `\B` of Unicode word characters
	ascii_word:      bool, // of ASCII ones
	semi_end:        bool, // the program has `\Z`, or `$` outside a multiline pattern
	empty_loops:     bool, // the program has a loop whose body can match empty
	keeps:           bool, // the program has `\K`
	asserts:         bool, // the program has an assertion, without which a closure reads no class
	used:            [CLASSES]bool, // the classes a character after a place can have, the text's end among them
	restart_dies:    bool, // a thread at the program's start reaches nothing past the text's start
	looks:           [dynamic]Leading_Look, // the look-aheads the program begins with (`leading_looks`)
	stamp, walk:     u32,
	in_set:          []u32, // the stamp of the set that last held each thread
	pc_seen:         []u32, // the walk number of the closure that last reached each instruction
	item_seen:       []u32, // the walk number of the closure that last took each item
	todo:            [dynamic]int,
	row_key:         [dynamic]u32,
}

// Returns class `c` of the character before a place, reduced to the assertions read.
@(require_results)
seen_class_for :: proc "contextless" (lines, word, ascii_word: bool, c: int) -> int {
	if c == EDGE || c == NEWLINE && lines || c == WORD && (word || ascii_word) {
		return c
	}
	return OTHER
}

@(require_results)
seen_class :: proc "contextless" (b: ^Builder, c: int) -> int {
	return seen_class_for(b.lines, b.word, b.ascii_word, c)
}

// Collects the look-aheads an ECMA program begins with after `^` into `b.looks`. False for a program with a look-around
// anywhere else. Anchored at the text's start, each look-ahead tests a prefix of the text, which a product of automata
// runs. The program's own automaton skips them.
leading_looks :: proc(b: ^Builder) -> bool {
	insts := b.re.insts
	charge(b, len(insts)) or_return
	anchored := false
	pc := 0
	lead: for ; pc < len(insts); pc += 1 {
		ins := insts[pc]
		#partial switch ins.op {
		case .Save, .Set, .Unset:
		case .Assert:
			if Assert_Kind(ins.a) != .Begin_Buf {
				break lead
			}
			anchored = true
		case .Look:
			kind := Look_Kind(ins.a)
			if !b.re.ecma || !anchored || kind != .Ahead && kind != .Not_Ahead || len(b.looks) == DFA_MAX_LOOKS {
				return false
			}
			for body in pc + 1 ..< int(ins.b) {
				if insts[body].op == .Look {
					return false
				}
			}
			append(&b.looks, Leading_Look{i32(pc + 1), kind == .Not_Ahead})
			pc = int(ins.b)
		case:
			break lead
		}
	}
	for ; pc < len(insts); pc += 1 {
		if insts[pc].op == .Look {
			return false
		}
	}
	return true
}

// Creates an item for each place where the program reads a character: one per character of a Str, one per
// one-character test, one per count a Rep can read at, and one for Match or Look_End. For an unbounded Rep every count
// from the minimum on reuses the last item. False for a program the automaton does not run.
enumerate_items :: proc(b: ^Builder) -> bool {
	re := b.re
	insts := re.insts
	b.base = make([]i32, len(insts))
	slice.fill(b.base, -1)
	charge(b, 0) or_return
	rep_body := false
	for ins, pc in insts {
		if rep_body {
			rep_body = false
			continue
		}
		first := i32(len(b.items))
		#partial switch ins.op {
		case .Match, .Look_End:
			append(&b.items, Item{i32(pc), MATCH_ITEM})
		case .Assert:
			b.asserts = true
			#partial switch Assert_Kind(ins.a) {
			case .Begin_Buf, .End_Buf:
			case .Semi_End_Buf:
				b.semi_end = true
			case .Begin_Line, .End_Line:
				b.lines = true
			case .Word_Boundary, .Not_Word_Boundary:
				b.word = true
			case .Ascii_Boundary, .Not_Ascii_Boundary:
				b.ascii_word = true
			case:
				return false
			}
			continue
		case .Str:
			lit := re.bytes[ins.a:][:ins.b]
			if len(lit) > (DFA_MAX_ITEMS - len(b.items)) * utf8.UTF_MAX {
				return false
			}
			for r in lit {
				if len(b.items) >= DFA_MAX_ITEMS {
					return false
				}
				atom := rune_atom(b, r) or_return
				append(&b.items, Item{i32(pc), atom})
			}
		case .Class, .Any, .Any_All, .Char_Fold:
			atom := inst_atom(b, ins) or_return
			append(&b.items, Item{i32(pc), atom})
		case .Rep, .Rep_Lazy:
			count := max(int(ins.a), 1) if ins.b < 0 else int(ins.b)
			if count > DFA_MAX_ITEMS - len(b.items) {
				return false
			}
			atom := inst_atom(b, insts[pc + 1]) or_return
			for _ in 0 ..< count {
				append(&b.items, Item{i32(pc), atom})
			}
			rep_body = true
		case .Check:
			b.empty_loops = true
			continue
		case .Save:
			b.keeps ||= ins.a == 0
			continue
		case .Split, .Split_Head, .Jmp, .Set, .Unset, .Look:
			continue
		case:
			return false
		}
		b.base[pc] = first
		if len(b.items) > DFA_MAX_ITEMS {
			return false
		}
	}
	return !(b.word && b.ascii_word)
}

add_item :: #force_inline proc(b: ^Builder, set: ^[dynamic]u32, it: u32) {
	if b.in_set[it] != b.stamp {
		b.in_set[it] = b.stamp
		append(set, it)
	}
}

// Whether assertion `kind` holds between a character of class `before` and one of class `after`.
@(require_results)
holds :: proc "contextless" (kind: Assert_Kind, before, after: int) -> bool {
	#partial switch kind {
	case .Begin_Buf:
		return before == EDGE
	case .End_Buf:
		return after == EDGE
	case .Semi_End_Buf:
		return after == EDGE || after == FINAL
	case .Begin_Line:
		// Oniguruma's `^` does not hold after a newline that ends the text.
		return before == EDGE || before == NEWLINE && after != EDGE
	case .End_Line:
		return after == EDGE || after == NEWLINE || after == FINAL
	case .Word_Boundary, .Ascii_Boundary:
		return (before == WORD) != (after == WORD)
	case .Not_Word_Boundary, .Not_Ascii_Boundary:
		return (before == WORD) == (after == WORD)
	}
	return false
}

// Walks epsilon-reachable items from `pc` between classes `before` and `after`, appending unique item indices to `out`.
@(require_results)
closure_walk :: proc(
	insts: []Inst,
	base: []i32,
	pc, before, after: int,
	walk: u32,
	pc_seen, item_seen: []u32,
	todo: ^[dynamic]int,
	out: ^[dynamic]u32,
	$LAZY: bool,
	b: ^Builder = nil,
	gate: ^Gate = nil,
) -> bool {
	take :: #force_inline proc(out: ^[dynamic]u32, item_seen: []u32, walk: u32, it: i32, $LAZY: bool) -> bool {
		if item_seen[it] != walk {
			item_seen[it] = walk
			when LAZY {
				return gate_append(out, u32(it))
			} else {
				append(out, u32(it))
			}
		}
		return true
	}
	// The instructions are visited in the order of their alternatives, so the items come out in that order. An entry
	// past the program is a lazy Rep's first item, taken after its exit.
	clear(todo)
	append(todo, pc)
	when LAZY {
		if gate.failed {
			return false
		}
	}
	for len(todo) > 0 {
		at := pop(todo)
		if at >= len(insts) {
			take(out, item_seen, walk, base[at - len(insts)], LAZY) or_return
			continue
		}
		if pc_seen[at] == walk {
			continue
		}
		pc_seen[at] = walk
		when !LAZY {
			charge(b, 1) or_return
		}
		ins := insts[at]
		#partial switch ins.op {
		case .Match, .Str, .Class, .Any, .Any_All, .Char_Fold, .Look_End:
			take(out, item_seen, walk, base[at], LAZY) or_return
		case .Assert:
			if holds(Assert_Kind(ins.a), before, after) {
				append(todo, at + 1)
			}
		case .Split:
			append(todo, int(ins.b), int(ins.a))
		case .Split_Head:
			append(todo, int(ins.b), at + 1)
		case .Jmp:
			append(todo, int(ins.a))
		case .Look:
			// Only a leading look-ahead reaches here. Its body is a part of the product, so the thread skips it.
			append(todo, int(ins.b) + 1)
		case .Save, .Set, .Unset, .Check:
			// An empty iteration that Check ends or fails is a path the loop's exit already takes.
			append(todo, at + 1)
		case .Rep:
			take(out, item_seen, walk, base[at], LAZY) or_return
			if ins.a == 0 {
				append(todo, at + 2)
			}
		case .Rep_Lazy:
			append(todo, len(insts) + at)
			if ins.a == 0 {
				append(todo, at + 2)
			}
		}
		when LAZY {
			if gate.failed {
				return false
			}
		}
	}
	return true
}

// Returns the items, Match among them, that a thread at instruction `pc` reaches through instructions that read
// nothing, between a character of class `before` and one of class `after`. Each visited instruction is charged. The
// result is cached in `b.closures`.
@(require_results)
closure_of :: proc(b: ^Builder, pc, before, after: int) -> (reach: []u32, ok: bool) {
	before, after := before, after
	if !b.asserts {
		before, after = 0, 0
	}
	key := u32((pc * CLASSES + before) * CLASSES + after)
	if cached, seen := b.closures[key]; seen {
		return cached, true
	}
	b.walk += 1
	set := make([dynamic]u32)
	closure_walk(b.re.insts, b.base, pc, before, after, b.walk, b.pc_seen, b.item_seen, &b.todo, &set, false, b = b) or_return
	charge(b, 0) or_return
	b.closures[key] = set[:]
	return set[:], charge(b, 0)
}

@(require_results)
expand_threads :: proc(
	items: []Item,
	in_set: []u32,
	stamp: u32,
	set: ^[dynamic]u32,
	threads: []u32,
	before, after: int,
	$STOP: bool,
	ctx: $C,
	$get_closure: proc(ctx: C, pc, before, after: int) -> ([]u32, bool),
) -> (
	matched: bool,
	ok: bool,
) {
	n := len(items)
	clear(set)
	walk: for x in threads {
		if int(x) < n {
			if in_set[x] != stamp {
				in_set[x] = stamp
				append(set, x)
			}
			continue
		}
		reach := get_closure(ctx, int(x) - n, before, after) or_return
		for it in reach {
			if items[it].atom == MATCH_ITEM {
				matched = true
				when STOP {
					break walk
				}
			} else if in_set[it] != stamp {
				in_set[it] = stamp
				append(set, it)
			}
		}
	}
	return matched, true
}

// Fills `set` with the reading items `threads` reach, in order, between a character of class `before` and one of class
// `after`, and returns whether Match is among what they reach. With `$stop` the reach ends at the first Match, since
// the threads after it are ones the backtracker would try only if that match failed.
expand :: proc(
	b: ^Builder,
	set: ^[dynamic]u32,
	threads: []u32,
	before, after: int,
	$stop: bool,
) -> (
	matched: bool,
	ok: bool,
) {
	b.stamp += 1
	return expand_threads(b.items[:], b.in_set, b.stamp, set, threads, before, after, stop, b, proc(b: ^Builder, pc, before, after: int) -> (reach: []u32, ok: bool) {
		reach = closure_of(b, pc, before, after) or_return
		charge(b, len(reach)) or_return
		return reach, true
	})
}

// Returns the threads after reading item `it`'s character, in the order of their alternatives: the next item of the
// same instruction, or a thread at the instruction that follows.
@(require_results)
after_read :: proc "contextless" (b: ^Builder, it: int) -> (out: After) {
	n := len(b.items)
	pc := int(b.items[it].pc)
	ins := b.re.insts[pc]
	#partial switch ins.op {
	case .Str:
		if it + 1 < n && int(b.items[it + 1].pc) == pc {
			out.vals[0] = u32(it + 1)
		} else {
			out.vals[0] = u32(n + pc + 1)
		}
		out.len = 1
	case .Rep, .Rep_Lazy:
		count := it - int(b.base[pc]) + 1
		if ins.b < 0 {
			out.vals[out.len] = u32(int(b.base[pc]) + min(count, max(int(ins.a) - 1, 0)))
			out.len += 1
		} else if count < int(ins.b) {
			out.vals[out.len] = u32(int(b.base[pc]) + count)
			out.len += 1
		}
		if count >= int(ins.a) {
			out.vals[out.len] = u32(n + pc + 2)
			out.len += 1
			if ins.op == .Rep_Lazy && out.len == 2 {
				out.vals[0], out.vals[1] = out.vals[1], out.vals[0]
			}
		}
	case:
		out.vals[0] = u32(n + pc + 1)
		out.len = 1
	}
	return out
}

// Whether a backtracker's search of `d`'s program over `left` bytes stays within `limit` retries at each start.
@(require_results)
retries_bounded :: proc "contextless" (d: ^Dfa, left, limit: int) -> bool {
	if d.splits < 0 || left < 0 || limit < 0 {
		return false
	}
	most, bound := uint(limit), uint(max(int(d.splits) + len(d.reps), 1))
	if bound > most {
		return false
	}
	for _ in 0 ..< d.splits {
		if bound > most >> 1 {
			return false
		}
		bound *= 2
	}
	span := uint(left) + 1
	for r in d.reps {
		next, overflow := intrinsics.overflow_mul(bound, span if r < 0 else min(uint(r), span))
		if overflow || next > most {
			return false
		}
		bound = next
	}
	return true
}
