package css

import "stury:lib/base/kernel"
import "stury:lib/core/tape"

// Attribute selector evaluation (`[name]`, `=`, `~=`, `|=`, `^=`, `$=`, `*=`, with `i`/`s` flags) over `tape.Fact`
// entries attached to an element node.

// Whether the element at frame `at` has the attribute `t` names with a value its operator takes.
@(private)
attribute :: #force_no_inline proc(m: ^Matcher, t: Test, at: Frame) -> bool {
	if len(m.doc.facts) == 0 {
		return false
	}
	want := text(m, t.payload.match.name)
	plain_doc := .Held not_in m.doc.flags
	for fact in tape.facts_of(m.doc, at.value) {
		if fact.kind != .Attribute {
			continue
		}
		if plain_doc && .Name_Decodes not_in fact.marks && int(fact.spelling) != len(want) {
			continue
		}
		name, value := tape.attribute(m.doc, fact)
		name_s, plain_n := node_string_plain(m, name)
		if !plain_n {
			if !attribute_name_slow(m, name, want) {
				if m.err != nil {
					return false
				}
				continue
			}
		} else if !names_equal(m.opts.fold, name_s, want) {
			continue
		}
		if t.op == .Exists {
			return true
		}
		val_s, plain_v := node_string_plain(m, value)
		if !plain_v {
			return attribute_value_slow(m, t, value)
		}
		return value_matches(t, val_s, text(m, t.payload.match.value))
	}
	return false
}

@(private = "file", cold)
attribute_name_slow :: #force_no_inline proc(m: ^Matcher, name: tape.Token, want: string) -> bool {
	name_buf: [64]u8 = ---
	name_s := node_string(m, name, name_buf[:])
	return m.err == nil && names_equal(m.opts.fold, name_s, want)
}

@(private = "file", cold)
attribute_value_slow :: #force_no_inline proc(m: ^Matcher, t: Test, value: tape.Token) -> bool {
	value_buf: [256]u8 = ---
	val_s := node_string(m, value, value_buf[:])
	return m.err == nil && value_matches(t, val_s, text(m, t.payload.match.value))
}

@(private = "file")
value_matches :: proc "contextless" (t: Test, have, want: string) -> bool {
	fold := .Fold in t.flags
	switch t.op {
	case .Exists:
		return true
	case .Equals:
		return names_equal(fold, have, want)
	case .Dash:
		return names_equal(fold, have, want) || len(have) > len(want) && have[len(want)] == '-' && names_equal(fold, have[:len(want)], want)
	case .Prefix:
		return len(want) > 0 && len(have) >= len(want) && names_equal(fold, have[:len(want)], want)
	case .Suffix:
		return len(want) > 0 && len(have) >= len(want) && names_equal(fold, have[len(have) - len(want):], want)
	case .Substring:
		if len(want) == 0 || len(have) < len(want) {
			return false
		}
		if !fold {
			return kernel.index_bytes(transmute([]u8)have, transmute([]u8)want) >= 0
		}
		for i in 0 ..= len(have) - len(want) {
			if fold_equal(have[i:][:len(want)], want) {
				return true
			}
		}
		return false
	case .Includes:
		if len(want) == 0 {
			return false
		}
		for i := 0; i < len(have); {
			for i < len(have) && kernel.is_markup_ws(have[i]) {
				i += 1
			}
			j := i
			for j < len(have) && !kernel.is_markup_ws(have[j]) {
				j += 1
			}
			if j > i && names_equal(fold, have[i:j], want) {
				return true
			}
			i = j
		}
		return false
	}
	return false
}
