#+private
package regex

// The backtracking matcher. It tries a program's alternatives in order as Oniguruma does, so its matches and captures
// are Oniguruma's. Its stack is capped, where Oniguruma's grows without bound. search.odin runs it.

import "base:runtime"
import "core:slice"
import "core:strings"

Entry_Kind :: enum u8 {
	Branch, // resume at pc, position a (under $SET, b holds len(m.log))
	Restore, // slot a had value b
	Barrier, // the Look at pc began at position a (under $SET, b holds len(m.log))
	Give_Back, // a greedy Rep at pc stopped at a, and may give back to b
	Take_More, // a lazy Rep at pc stopped at a after b runes, and may take more
	Retract, // the callout of data a was passed, and counts as the match backs past it (`retract`)
	Call_Frame, // a call returns to pc
	Return, // a call returned
	Mem_Start, // group a of a recursion began at position b
	Mem_End, // group a of a recursion ended
	Limit, // the limit was a
}

// The entry kinds that the end of a look or atomic group keeps from its body: all but the alternatives.
@(private = "file")
KEPT :: bit_set[Entry_Kind]{.Restore, .Retract, .Call_Frame, .Return, .Mem_Start, .Mem_End, .Limit}

Entry :: struct {
	kind: Entry_Kind,
	pc:   i32,
	a, b: int,
}
#assert(size_of(Entry) == (24 when size_of(int) == 8 else 16))

// Shrinks a dynamic array's length in place without calling into runtime resize. Caller guarantees `0 <= n <= len(a)`.
shrink_len :: #force_inline proc "contextless" (a: ^[dynamic]$T, n: int) {
	(^runtime.Raw_Dynamic_Array)(a).len = n
}

// Pushes an entry onto the match stack. Growth goes through `grow_stack`, which enforces `MAX_STACK` / `m.room` and
// reports allocator failure with `MEMORY_OUT`.
@(require_results)
push :: #force_inline proc(m: ^Matcher, e: Entry, $SET: bool) -> bool {
	raw := (^runtime.Raw_Dynamic_Array)(m.stack)
	if raw.len >= raw.cap {
		grow_stack(m, SET) or_return
	}
	#no_bounds_check ([^]Entry)(raw.data)[raw.len] = e // raw.len < raw.cap after grow_stack
	raw.len += 1
	return true
}

@(require_results)
save_slot :: #force_inline proc(m: ^Matcher, slot, val: int, $SET: bool) -> bool {
	push(m, {kind = .Restore, a = slot, b = m.slots[slot]}, SET) or_return
	m.slots[slot] = val
	return true
}

// Pushes a backtracking alternative. With `$SET`, fails with `MEMORY_OUT` once stack and log reach half of `m.room`.
@(private = "file", require_results)
branch :: #force_inline proc(m: ^Matcher, target: i32, pos: int, $SET: bool) -> bool {
	when SET {
		if u64(len(m.stack)) * size_of(Entry) + u64(len(m.log)) * size_of(u32) >= u64(m.room >> 1) {
			m.err = MEMORY_OUT
			return false
		}
	}
	return push(m, {kind = .Branch, pc = target, a = pos, b = len(m.log) when SET else 0}, SET)
}

@(private = "file", require_results)
charge_retry :: #force_inline proc "contextless" (m: ^Matcher, $SET: bool) -> bool {
	when SET {
		if m.limited && over_budget(m) {
			return false
		}
		m.retries += 1
	} else {
		m.retries += 1
		if m.retries > m.retry_cap {
			m.err = STEPS_OUT
			return false
		}
	}
	return true
}

// Runs the program from `at`: true on a match (written to m.caps), false on none or on an error in m.err.
@(require_results)
run :: proc(m: ^Matcher, at: int, $EXT, $SET: bool) -> bool {
	re, s := m.re, m.s
	insts := re.insts
	slots := m.slots
	slice.fill(slots, -1)
	slots[0] = at
	for c, i in re.callouts {
		if c.kind != .Total_Count {
			m.counts[i] = 0 // Oniguruma clears a callout's data at each start, except TOTAL_COUNT's
		}
	}
	clear(m.stack)
	when SET {
		m.looking = 0
		skipped_caps, replaying := false, false
	} else {
		if m.retries != 0 {
			m.earlier += u64(m.retries)
			m.retries = 0
			if m.limited {
				allowed := u64(m.allowed)
				left := allowed - m.earlier if m.earlier < allowed else 0
				m.retry_cap = min(m.retry_cap, int(left))
			}
		}
	}
	when EXT {
		m.limit, m.depth = len(m.s), 0
	}
	pc, pos := 0, at
	m.keep = at
	for {
		ins := insts[pc]
		ok := true
		when SET {
			if row := row_of(m, pc, pos); !first_visit(m, row, pos, true) {
				// A pair that a look-around's body is known to match from jumps straight to its end during search.
				// When the caller reads groups and the body holds some, replay only the winning start on Match.
				if m.good != nil && in_good(m, row, pos) {
					look := int(re.visited.owner[pc])
					has_caps := insts[look + 1].op == .Unset && len(m.caps) > 2
					if !replaying || !has_caps {
						skipped_caps ||= has_caps
						pc = int(insts[look].b)
						ins = insts[pc]
					} else {
						charge_retry(m, SET) or_return
					}
				} else {
					ok = false
				}
			}
		}
		if ok {
			switch ins.op {
			case .Match:
				if re.not_empty && pos == at {
					ok = false
					break
				}
				when SET {
					if skipped_caps {
						skipped_caps, replaying = false, true
						reset_replay(m, at)
						pc, pos = 0, at
						continue
					}
				}
				// A \K in a look-ahead may keep past the end, where Oniguruma starts the match at its end.
				if !re.longest {
					if caps := m.caps; len(caps) > 0 {
						src := slots[:len(caps)]
						for &dst, i in caps {
							dst = src[i]
						}
						caps[0], caps[1] = min(caps[0], pos), pos
					}
					return true
				}
				record_longest(m, at, pos)
				ok = false
			case .Str:
				if ins.b == 1 {
					ok = pos < len(s) && s[pos] == re.bytes[ins.a]
					pos += 1
				} else {
					lit := re.bytes[ins.a:][:ins.b]
					ok = strings.has_prefix(s[pos:], lit)
					pos += len(lit)
				}
				pc += 1
			case .Any, .Any_All, .Class, .Char_Fold:
				next := step(re, ins, s, pos)
				ok = next >= 0
				pos = next
				pc += 1
			case .Split:
				branch(m, ins.b, pos, SET) or_return
				pc = int(ins.a)
			case .Split_Head:
				if pos >= len(s) || s[pos] != byte(ins.a) {
					pc = int(ins.b)
					continue
				}
				branch(m, ins.b, pos, SET) or_return
				pc += 1
			case .Jmp:
				pc = int(ins.a)
			case .Save:
				save_slot(m, int(ins.a), pos, SET) or_return
				if ins.b != 0 {
					// Oniguruma pushes a referenced group's start (OP_MEM_START_PUSH), which unsets its end until
					// the group closes again. A backreference or condition inside the group sees it unset, and never
					// a start past the last iteration's end.
					save_slot(m, int(ins.a) + 1, -1, SET) or_return
				}
				pc += 1
			case .Set:
				slots[ins.a] = pos
				pc += 1
			case .Assert:
				kind := Assert_Kind(ins.a)
				if kind == .Mismatch {
					return false
				}
				if kind == .Skip {
					m.skip = max(m.skip, pos)
				}
				if kind < .Error {
					ok = assert_at(m, kind, pos)
				} else {
					end: bool
					ok, end = callout(m, int(ins.b))
					if end {
						return false
					}
				}
				pc += 1
			case .Backref:
				if ins.b == 0 {
					groups := re.refs[ins.a]
					if len(groups) == 1 {
						g := groups[0]
						lo, hi := slots[2 * g], slots[2 * g + 1]
						if lo < 0 || hi < 0 {
							ok = re.ecma
						} else if n := hi - lo; n == 0 {
							// Empty group matches immediately.
						} else if n > len(s) - pos {
							ok = false
						} else {
							#no_bounds_check eq := s[pos] == m.s[lo] // n > 0 && pos + n <= len(s); lo < hi <= len(m.s)
							if eq && (n == 1 || strings.has_prefix(s[pos:], m.s[lo:hi])) {
								pos += n
							} else {
								ok = false
							}
						}
						pc += 1
						break
					}
				}
				next := backref(m, ins.a, ins.b, pos)
				ok = next >= 0
				pos = next
				pc += 1
			case .Look:
				push(m, {kind = .Barrier, pc = i32(pc), a = pos, b = len(m.log) when SET else 0}, SET) or_return
				when SET {
					m.looking += 1
				}
				pc += 1
			case .Look_End:
				k := len(m.stack) - 1
				for k >= 0 && m.stack[k].kind != .Barrier {
					k -= 1
				}
				bar := m.stack[k]
				when SET {
					settle(m, bar)
				}
				switch kind := Look_Kind(insts[bar.pc].a); kind {
				case .Not_Ahead, .Not_Behind:
					// The body matched, so the assertion fails: undo the body and fail past it.
					for len(m.stack) > k {
						undo(m, pop(m.stack), EXT)
					}
					ok = false
				case .Ahead, .Behind, .Atomic:
					// Drops the body's alternatives and keeps what it captured, which is undone when the match backs past
					// it.
					w := k
					for j in k + 1 ..< len(m.stack) {
						if m.stack[j].kind in KEPT {
							m.stack[w] = m.stack[j]
							w += 1
						}
					}
					when SET {
						shrink_len(m.stack, w)
					} else {
						resize(m.stack, w)
					}
					// A look-behind continues where its body ends. Oniguruma's look-behind of one length does not
					// restore the position, which leaves it where it began, or past that when it began within a
					// character. ECMA's matches leftwards, so it is restored.
					if kind == .Ahead || kind == .Behind && re.ecma {
						pos = bar.a
					}
					pc += 1
				}
			case .Back:
				for _ in 0 ..< ins.a {
					if pos == 0 {
						ok = false
						break
					}
					pos = step_back(s, pos, 0)
				}
				pc += 1
			case .Check:
				if slots[ins.a] != pos {
					pc += 1
				} else if ins.b >= 0 {
					pc = int(ins.b)
				} else {
					ok = false
				}
			case .Unset:
				unset_slots(m, ins.a, ins.b, SET) or_return
				pc += 1
			case .Cond:
				if cond_matched(m, ins.a) {
					pc += 1
				} else if ins.b >= 0 {
					pc = int(ins.b)
				} else {
					ok = false
				}
			case .Linebreak:
				// Oniguruma's \R is (?>\r\n|[\n\v\f\r\x{85}\x{2028}\x{2029}]), whose second alternative costs a retry.
				next := linebreak(s, pos)
				if next != pos + 2 || s[pos] != '\r' {
					charge_retry(m, SET) or_return
				}
				ok = next >= 0
				pos = next
				pc += 1
			case .Grapheme:
				next := grapheme(s, pos, &m.behind)
				ok = next >= 0
				pos = next
				pc += 1
			case .Rep, .Rep_Lazy:
				one := insts[pc + 1]
				count, p := 0, pos
				if min_n := int(ins.a); min_n > 0 {
					if one.op == .Class {
						cls := re.classes[one.a]
						for count < min_n && p < len(s) {
							#no_bounds_check c := s[p] // p < len(s)
							if c < 0x80 {
								if !has_bit(cls.ascii[:], int(c)) { break }
								p += 1
							} else if p = step_class_non_ascii(cls, s, p); p < 0 {
								break
							}
							count += 1
						}
					} else {
						for count < min_n {
							if p = step(re, one, s, p); p < 0 { break }
							count += 1
						}
					}
					if count < min_n {
						ok = false
						break
					}
				}
				if ins.op == .Rep_Lazy {
					if ins.b < 0 || count < int(ins.b) {
						push(m, {kind = .Take_More, pc = i32(pc), a = p, b = count}, SET) or_return
					}
				} else {
					lo := p
					// With `$SET` an unbounded repeat marks each stop past where it began in its body's row, which `run`
					// never visits. It walks no further than a stop an earlier walk marked, because that walk tries the
					// stops from there. Past where it began, no loop iteration has matched nothing, so the row is the
					// first.
					when SET {
						row := stop_row(m, pc)
						if ins.b < 0 && p > pos && !first_visit(m, row, p, false) {
							ok = false
							break
						}
					}
					if one.op == .Class {
						cls := re.classes[one.a]
						if ins.b < 0 {
							for p < len(s) {
								#no_bounds_check c := s[p] // p < len(s)
								next: int
								if c < 0x80 {
									if !has_bit(cls.ascii[:], int(c)) { break }
									next = p + 1
								} else if next = step_class_non_ascii(cls, s, p); next < 0 {
									break
								}
								when SET {
									if !first_visit(m, row, next, false) { break }
								}
								p = next
							}
						} else {
							for max_n := int(ins.b); count < max_n && p < len(s); count += 1 {
								#no_bounds_check c := s[p] // p < len(s)
								if c < 0x80 {
									if !has_bit(cls.ascii[:], int(c)) { break }
									p += 1
								} else if next := step_class_non_ascii(cls, s, p); next < 0 {
									break
								} else {
									p = next
								}
							}
						}
					} else {
						for ins.b < 0 || count < int(ins.b) {
							next := step(re, one, s, p)
							if next < 0 { break }
							when SET {
								if ins.b < 0 && !first_visit(m, row, next, false) { break }
							}
							p = next
							count += 1
						}
					}
					if p > lo {
						push(m, {kind = .Give_Back, pc = i32(pc), a = p, b = lo}, SET) or_return
					}
					if count < int(ins.b) {
						// Oniguruma keeps an alternative for each optional copy it tries, so the copy that does
						// not match costs it a retry.
						charge_retry(m, SET) or_return
					}
				}
				pos = p
				pc += 2
			case .Count_Reset:
				save_slot(m, int(ins.a), 0, SET) or_return
				pc += 1
			case .Count, .Count_Lazy:
				k, bounds := slots[ins.a], insts[pc + 1]
				if k < int(bounds.a) {
					pc += 2
					break
				}
				if k >= int(bounds.b) {
					pc = int(ins.b)
					break
				}
				branch(m, ins.b if ins.op == .Count else i32(pc + 2), pos, SET) or_return
				pc = pc + 2 if ins.op == .Count else int(ins.b)
			case .Count_Next:
				save_slot(m, int(ins.a), slots[ins.a] + 1, SET) or_return
				pc = int(ins.b)
			case .Count_Check:
				loop := insts[ins.b]
				if slots[ins.a] != pos || slots[loop.a] < int(insts[ins.b + 1].a) {
					pc += 1
				} else {
					ok = false
				}
			case .Call, .Return, .Mem_Start, .Mem_End, .Limit_Save, .Limit_Cut, .Limit_Restore, .Limit_Clear:
				when EXT {
					ok = call_or_limit(m, ins.op, ins.a, &pc, pos)
					if !ok && m.err.kind != .None {
						return false
					}
					s = m.s[:m.limit]
				} else {
					unreachable()
				}
			}
		}
		if !ok {
			if !backtrack(m, &pc, &pos, EXT, SET) {
				return false
			}
			when EXT {
				s = m.s[:m.limit]
			}
		}
	}
}

// Undoes entry `e`, which is not an alternative or a barrier, as the match backs past it.
@(private = "file")
undo :: #force_inline proc(m: ^Matcher, e: Entry, $EXT: bool) {
	#partial switch e.kind {
	case .Restore:
		m.slots[e.a] = e.b
	case .Retract:
		retract(m, e.a)
	}
	when EXT {
		#partial switch e.kind {
		case .Limit:
			m.limit = e.a
		case .Call_Frame:
			m.depth -= 1
		case .Return:
			m.depth += 1
		}
	}
}

// Whether the retries have used the search's budget, with the error set when they have.
@(private = "file", require_results)
over_budget :: #force_inline proc "contextless" (m: ^Matcher) -> bool {
	if m.retries < m.budget {
		return false
	}
	m.err = STEPS_OUT if m.limited else BUDGET_OUT
	return true
}

// Resumes at the latest alternative, undoing the captures made since. Returns false when none is left.
@(private = "file", require_results)
backtrack :: proc(m: ^Matcher, pc, pos: ^int, $EXT, $SET: bool) -> bool {
	for len(m.stack) > 0 {
		e := pop(m.stack)
		#partial switch e.kind {
		case .Barrier:
			when SET {
				shrink_len(m.log, e.b)
				m.looking -= 1
			}
			look := m.re.insts[e.pc]
			if k := Look_Kind(look.a); k == .Not_Ahead || k == .Not_Behind {
				pc^, pos^ = int(look.b) + 1, e.a
				return true
			}
			continue
		case .Branch:
			when SET {
				// The engine's own budget counts only the stops of bounded repeats, which can outnumber the pairs.
				if m.limited && over_budget(m) {
					return false
				}
				shrink_len(m.log, e.b)
			}
			pc^, pos^ = int(e.pc), e.a
		case .Give_Back:
			// Every other entry was pushed at a pair's first visit, so only a bounded repeat's stops, given back or
			// taken lazily, can outnumber the pairs and spend the budget.
			when SET {
				if over_budget(m) {
					return false
				}
			}
			p := step_back(m.s, e.a, e.b)
			if p > e.b {
				push(m, {kind = .Give_Back, pc = e.pc, a = p, b = e.b}, SET) or_return
			}
			pc^, pos^ = int(e.pc) + 2, p
		case .Take_More:
			when SET {
				if over_budget(m) {
					return false
				}
			}
			rep := m.re.insts[e.pc]
			src := m.s[:m.limit] when EXT else m.s
			next := step(m.re, m.re.insts[e.pc + 1], src, e.a)
			if next < 0 {
				charge_retry(m, SET) or_return
				continue
			}
			when SET {
				// as a greedy repeat marks its stops
				if rep.b < 0 && !first_visit(m, stop_row(m, int(e.pc)), next, false) {
					if m.limited {
						charge_retry(m, SET) or_return
					}
					continue
				}
			}
			if rep.b < 0 || e.b + 1 < int(rep.b) {
				push(m, {kind = .Take_More, pc = e.pc, a = next, b = e.b + 1}, SET) or_return
			}
			pc^, pos^ = int(e.pc) + 2, next
		case:
			undo(m, e, EXT)
			continue
		}
		m.retries += 1
		when !SET {
			if m.retries > m.retry_cap {
				m.err = STEPS_OUT
				return false
			}
		}
		return true
	}
	return false
}
