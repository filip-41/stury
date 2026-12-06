package xml

import "base:intrinsics"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Token emission, hook action handling (`Skip`/`Rest`/`Keep`), room growth, and mixed-content `#text` emission for the
// XML walk.

// The open count of the document's `Object`. A `Rest` mutes the walk for the most a `u64` holds, which no `End` ends.
@(private)
DOCUMENT :: max(u64) - 1

// What `emit` reports: the walk goes on, the hook stopped it, or the token is wider than `Token.n` holds.
@(private)
Emitted :: enum u8 {
	Next,
	Stop,
	Wide,
}

// Gives the hook the token of `n` bytes at `lo`, growing the hook's room first for a node it has no place for. The
// walk takes a step of `Budget.steps` per container and stops at the first past it. `open` is the open count of the
// element whose `Object` this is, which a `Skip` or a keep of it lasts to, and `DOCUMENT` for the document's.
@(private)
emit :: #force_inline proc "contextless" (w: ^Walk($H, $LAX), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, kind: tape.Kind, role: tape.Role, lo: u64, n: int, spelling: u16 = 0, open: u64 = 0) -> Emitted {
	when LAX {
		if kind == .Object {
			w.steps -= 1
			if w.steps == 0 {
				return .Stop
			}
		}
	}
	when H == hook.No_Hooks {
		return .Next
	} else {
		C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
		when .Skips in C {
			if w.mute != 0 {
				return .Next
			}
			if w.skip_value && role == .Value && kind != .End {
				w.skip_value = false
				if kind == .Object {
					w.mute, w.mute_end = open, true
				}
				return .Next
			}
		}
		if u64(n) > u64(max(u32)) {
			return .Wide
		}
		t := tape.Token{lo, u32(n), kind, role, spelling}
		when .Keeps in C {
			if w.keep != 0 {
				return emit_kept(w, hs, t)
			}
		}
		when .Rooms in C {
			if kind != .End && role <= .Key && uintptr(hs.a) == w.rooms && !grow_room(w, hs, lo) {
				return .Stop
			}
		}
		a: hook.Action
		hs^, a = on(w.hooks, hs^, t)
		if a == .Next {
			return .Next
		}
		// A hook that passes members at their keys does so at most keys, so the skip stays in line.
		when .Skips in C {
			if role == .Key && a == .Skip {
				w.skip_value = true
				return .Next
			}
		}
		return answered(w, hs, a, t, open)
	}
}

// Emits an `.Attribute` fact token using `tape.attribute_token` so `Fact.marks` carries `.Decodes` and format bits.
@(private)
emit_attribute :: #force_inline proc "contextless" (w: ^Walk($H, $LAX), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, lo: u64, n, name_n: int, marks: tape.Fact_Marks) -> Emitted {
	if u64(n) > u64(max(u32)) {
		return .Wide
	}
	t, ok := tape.attribute_token(lo, u32(n), name_n, marks)
	if !ok {
		return .Wide
	}
	return emit(w, on, hs, t.kind, .Attribute, lo, n, t.spelling)
}

// Answers the action `a` other than `Next` the hook gave token `t`: a stop, or for the `Object` of the element with
// `open` open elements a skip, the rest of the text with no hook, or a keep through the inner hook, which is given `t`.
@(private = "file", cold)
answered :: #force_no_inline proc "contextless" (w: ^Walk($H, $LAX), hs: ^hook.Regs, a: hook.Action, t: tape.Token, open: u64) -> Emitted {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	when .Skips in C {
		if open != 0 {
			#partial switch a {
			case .Skip:
				w.mute = open
				return .Next
			case .Rest:
				w.mute = max(u64)
				return .Next
			case .Keep, .Keep_Stubs:
				when .Keeps in C {
					w.keep, w.keep_stubs = open, a == .Keep_Stubs
					// The inner hook's room is read anew for each token, as the inner and the outer hook grow theirs apart.
					return emit_kept(w, hs, t)
				}
			}
		}
	}
	return .Stop if a == .Stop else .Next
}

// Gives token `t` to the inner hook of the hook's `Keeps`, growing its room first for a node it has no place for.
@(private = "file", cold)
emit_kept :: #force_no_inline proc "contextless" (w: ^Walk($H, $LAX), hs: ^hook.Regs, t: tape.Token) -> Emitted {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	when .Keeps in C {
		K :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 3)
		Inner :: intrinsics.type_polymorphic_record_parameter_value(K, 0)
		when .Rooms in intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(Inner, hook.PROTOCOL_FIELD), 0) {
			inner := (^Inner)(hook.keeps_inner(w.hooks))
			if t.kind != .End && t.role <= .Key && uintptr(hs.a) == hook.rooms_end(inner) && !hook.rooms_grow(inner, hs, t.lo) {
				return .Stop
			}
		}
		a: hook.Action
		if w.keep_stubs {
			hs^, a = hook.keeps_give(w.hooks, hs^, t, true)
		} else {
			hs^, a = hook.keeps_give(w.hooks, hs^, t, false)
		}
		return .Stop if a == .Stop else .Next
	} else {
		return .Next
	}
}

@(private = "file", cold)
emit_keep_end :: #force_no_inline proc "contextless" (w: ^Walk($H, $LAX), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, lo: u64, n: int) -> Emitted {
	if r := emit(w, on, hs, .End, .Value, lo, n); r != .Next {
		return r
	}
	w.keep = 0
	return .Next
}

@(private, cold)
emit_mute_end :: #force_no_inline proc "contextless" (w: ^Walk($H, $LAX), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, lo: u64, n: int) -> Emitted {
	return emit(w, on, hs, .End, .Value, lo, n)
}

// Gives the `End` that closes the container of the element with `open` open elements, or the document's for
// `DOCUMENT`, spanning `n` bytes at `lo`: to the inner hook of a keep of it and then to the hook, and to the hook alone
// once a skip of it ends.
@(private)
emit_close :: #force_inline proc "contextless" (w: ^Walk($H, $LAX), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, open, lo: u64, n: int) -> Emitted {
	C :: intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0)
	when .Skips in C {
		if w.mute == open {
			w.mute = 0
			if w.mute_end {
				w.mute_end = false
				return .Next
			}
		}
	}
	when .Keeps in C {
		if w.keep == open {
			if r := emit_keep_end(w, on, hs, lo, n); r != .Next {
				return r
			}
		}
	}
	return emit(w, on, hs, .End, .Value, lo, n)
}

@(private = "file", cold)
grow_room :: #force_no_inline proc "contextless" (w: ^Walk($H, $LAX), hs: ^hook.Regs, at: u64) -> bool {
	when .Rooms in intrinsics.type_polymorphic_record_parameter_value(intrinsics.type_field_type(H, hook.PROTOCOL_FIELD), 0) {
		if !hook.rooms_grow(w.hooks, hs, at) {
			return false
		}
		w.rooms = hook.rooms_end(w.hooks)
	}
	return true
}

// The result for the token that `emit` refused: a stop of the walk, or a token wider than `Token.n` holds.
@(private, cold)
refused :: #force_no_inline proc "contextless" (w: ^Walk($H, $LAX), hs: hook.Regs, e: Emitted, p: [^]u8) -> u64 {
	if e == .Wide {
		return fault(w, hs, p, .Too_Wide)
	}
	return stopped(w, hs, p)
}

// The spelling of a text that the format decodes: a decode that reads the DTD under `dtd`.
@(private = "file")
text_spelling :: #force_inline proc "contextless" (decode, dtd: bool) -> u16 {
	return (tape.SPELLING_DECODE if decode else 0) | (SPELLING_DTD if dtd else 0)
}

// Gives the text of `n` bytes at `lo` of the element whose frame is `f` as its value, or as the value of a `#text`
// member: a null when it holds no character, else a string, or under `infer` a text with no decode that is `true`,
// `false` or a JSON number as that value.
@(private)
emit_text :: #force_inline proc "contextless" (w: ^Walk($H, $LAX), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, f: ^Frame, lo: u64, n: int, decode: bool) -> Emitted {
	when H == hook.No_Hooks {
		return .Next
	}
	kind := tape.Kind.String
	spelling: u16
	if n == 0 || decode && .Chars not_in f.flags {
		kind = .Null
	} else if !decode && w.infer && u64(n) <= u64(max(u32)) {
		t: tape.Token
		if intrinsics.expect(w.in_stored, false) {
			t = tape.infer_token(raw_data(w.dtd.bytes), lo - w.dtd.stored_base, u32(n))
		} else {
			when LAX {
				if w.in_subset {
					t = tape.infer_token(w.subset, lo - w.dtd.subset_lo, u32(n))
				} else {
					t = tape.infer_token(w.base, lo, u32(n))
				}
			} else {
				t = tape.infer_token(w.base, lo, u32(n))
			}
		}
		kind, spelling = t.kind, t.spelling
	} else {
		spelling = text_spelling(decode, .Dtd in f.flags)
	}
	return emit(w, on, hs, kind, .Value, lo, n, spelling)
}

// Opens the container of the element whose frame is `f`, with `e` open elements, when its first child starts at
// `child`: gives the `Object` and the text before the child as a `#text` member. Returns whether the walk is over, with
// its result.
@(private)
open_content :: #force_inline proc "contextless" (w: ^Walk($H, $LAX), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, f: ^Frame, e: u64, child: [^]u8) -> (result: u64, done: bool) {
	if .Object not_in f.flags {
		if r, over := open_element(w, on, hs, f, e, child); over {
			return r, true
		}
	}
	return text_member(w, on, hs, f, child)
}

@(private = "file", cold)
open_element :: #force_no_inline proc "contextless" (w: ^Walk($H, $LAX), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, f: ^Frame, e: u64, child: [^]u8) -> (result: u64, done: bool) {
	f.flags += {.Object}
	if r := emit(w, on, hs, .Object, .Value, at(w, f.tag), int(f.tag_n), 0, e); r != .Next {
		return refused(w, hs^, r, child), true
	}
	when H != hook.No_Hooks {
		if .Held in f.flags {
			if r, over := give_held(w, on, hs, f, child, .Comment); over {
				return r, true
			}
		}
	}
	return 0, false
}

// Gives the comments and instructions of frame `f`'s content before `upto` with role `role`: those of the first
// member, given after the element's `Object`, or the foot comments of an element with no child, given before its value.
@(private, cold)
give_held :: #force_no_inline proc "contextless" (w: ^Walk($H, $LAX), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, f: ^Frame, upto: [^]u8, role: tape.Role) -> (result: u64, done: bool) #no_bounds_check {
	f.flags -= {.Held}
	CDATA :: len("<![CDATA[")
	for x := w.base[f.text_lo:]; x < upto; {
		switch {
		case x[0] != '<':
			x = x[1:]
		case x[1] == '!' && x[2] == '[':
			x = run(w, x[CDATA:], upto, .Cdata, 0).q[3:]
		case:
			q, _ := misc_run(w, x, upto)
			if r, at_ := give_misc(w, on, hs, x, q, upto, false, role); r != .Next {
				return refused(w, hs^, r, at_), true
			}
			x = q
		}
	}
	return 0, false
}

// Gives the text run of frame `f` that ends at `end_of_run` as a `#text` member when it is text, and starts the next run.
@(private)
text_member :: #force_inline proc "contextless" (w: ^Walk($H, $LAX), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, f: ^Frame, end_of_run: [^]u8) -> (result: u64, done: bool) {
	when H != hook.No_Hooks {
		if .Seen in f.flags {
			if r, over := text_member_emit(w, on, hs, f, end_of_run); over {
				return r, true
			}
		}
		f.flags -= {.Seen, .Decode, .Chars, .Dtd}
		f.flags += {.Prev}
	}
	return 0, false
}

// Emits a mixed-content `#text` member out of line so `st_start` and `st_end` do not inline multiple hook copies.
@(private = "file", cold)
text_member_emit :: #force_no_inline proc "contextless" (w: ^Walk($H, $LAX), $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), hs: ^hook.Regs, f: ^Frame, end_of_run: [^]u8) -> (result: u64, done: bool) {
	lo := f.text_lo
	n := int(at(w, end_of_run) - lo)
	if r := emit(w, on, hs, .String, .Key, lo, 0, tape.SPELLING_DECODE | tape.SPELLING_TEXT_KEY); r != .Next {
		return refused(w, hs^, r, end_of_run), true
	}
	if r := emit_text(w, on, hs, f, lo, n, .Decode in f.flags); r != .Next {
		return refused(w, hs^, r, end_of_run), true
	}
	return 0, false
}
