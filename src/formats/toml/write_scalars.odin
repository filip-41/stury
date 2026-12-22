package toml

import "base:runtime"
import "core:math"
import base_sort "stury:lib/base/sort"
import "core:strconv"
import "core:strings"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Scalar, number, datetime, and duplicate-key validation for `toml.write`.

@(private)
check_no_dups :: proc(t: ^Writing, at: tape.Node_Index, lo, hi: int) -> bool {
	Key_Entry :: struct {
		name:  string,
		key:   tape.Node_Index,
		owned: bool,
	}
	n := hi - lo
	inline_buf: [16]Key_Entry
	entries := inline_buf[:n] if n <= len(inline_buf) else nil
	if entries == nil {
		aerr: runtime.Allocator_Error
		if entries, aerr = make([]Key_Entry, n, t.w.allocator); aerr != nil || len(entries) < n {
			t.w.err = aerr if aerr != nil else .Out_Of_Memory
			return false
		}
	}
	defer {
		for e in entries {
			if e.owned {
				delete(e.name, t.w.allocator)
			}
		}
		if n > len(inline_buf) {
			delete(entries, t.w.allocator)
		}
	}
	for m, i in t.members[lo:hi] {
		k := m.key
		if k == tape.NO_NODE || t.w.nodes[k].kind > .Plain {
			return refuse(t, k if k != tape.NO_NODE else at)
		}
		s, ok := write.text_of(&t.w, k)
		if !ok {
			return false
		}
		owned := write.in_scratch(&t.w, s)
		if owned {
			cloned, aerr := strings.clone(s, t.w.allocator)
			if aerr != nil {
				t.w.err = aerr
				return false
			}
			s = cloned
		}
		entries[i] = {name = s, key = k, owned = owned}
	}
	base_sort.by(entries, proc(a, b: Key_Entry) -> bool {return a.name < b.name})
	for i in 1 ..< n {
		if entries[i].name == entries[i - 1].name {
			return refuse(t, entries[i].key)
		}
	}
	return true
}

// Writes a TOML date/time span, inserting `:00` for TOML 1.1 no-seconds times when targeting TOML 1.0.
@(private = "file")
put_datetime :: proc(t: ^Writing, span: []u8, dk: tape.Date_Kind) {
	if !t.v11 {
		if (dk == .Local_Time && len(span) == 5) || (dk == .Local_Datetime && len(span) == 16) {
			write.put(t.out, span)
			write.put(t.out, transmute([]u8)string(":00"))
			return
		}
		if dk == .Datetime && len(span) > 16 && span[16] != ':' {
			write.put(t.out, span[:16])
			write.put(t.out, transmute([]u8)string(":00"))
			write.put(t.out, span[16:])
			return
		}
	}
	write.put(t.out, span)
}

// Checks explicit `.Tag` / `.Tag_Number` facts on node `at` (e.g. from materialized reflow docs, YAML `!!timestamp`,
// or CBOR tags 0 / 1004) for a valid TOML date-time tag and payload. Returns the parsed `tape.Date_Kind` and true if
// `s` should be emitted unquoted.
@(private = "file")
fact_datetime :: proc(t: ^Writing, at: tape.Node_Index, s: string) -> (dk: tape.Date_Kind, ok: bool) {
	if !t.has_fact_tags {
		return .None, false
	}
	#assert(int(spell.Toml_Date_Kind.None) == int(tape.Date_Kind.None))
	#assert(int(spell.Toml_Date_Kind.Datetime) == int(tape.Date_Kind.Datetime))
	#assert(int(spell.Toml_Date_Kind.Local_Datetime) == int(tape.Date_Kind.Local_Datetime))
	#assert(int(spell.Toml_Date_Kind.Local_Date) == int(tape.Date_Kind.Local_Date))
	#assert(int(spell.Toml_Date_Kind.Local_Time) == int(tape.Date_Kind.Local_Time))
	for f in tape.facts_of(t.w.doc, at) {
		#partial switch f.kind {
		case .Tag:
			tag := string(tape.fact_body(t.w.doc, f))
			if want := tape.date_kind_from_tag(tag, true); want != .None {
				if got := tape.Date_Kind(spell.classify_toml_datetime(s, true)); got == want {
					t.tag_used += 1
					return got, true
				}
			} else if tape.is_yaml_timestamp_tag(tag) {
				if got := tape.Date_Kind(spell.classify_toml_datetime(s, true)); got != .None && got != .Local_Time {
					t.tag_used += 1
					return got, true
				}
			}
		case .Tag_Number:
			num, nok := tape.fact_number(t.w.doc, f)
			if !nok || (num.kind != .Uint && (num.kind != .Int || i64(num.bits) < 0)) {
				continue
			}
			want: tape.Date_Kind
			switch num.bits {
			case 0:    want = .Datetime
			case 1004: want = .Local_Date
			case:      continue
			}
			if got := tape.Date_Kind(spell.classify_toml_datetime(s, true)); got == want {
				t.tag_num_used += 1
				return got, true
			}
		}
	}
	return .None, false
}

// Emits a CBOR Tag 1 epoch number as a TOML UTC offset date-time (`YYYY-MM-DDTHH:MM:SS[.frac]Z`).
@(private = "file")
put_epoch_datetime :: proc(t: ^Writing, at: tape.Node_Index) -> bool {
	for f in tape.facts_of(t.w.doc, at) {
		if f.kind != .Tag_Number {
			continue
		}
		num, nok := tape.fact_number(t.w.doc, f)
		if !nok || (num.kind != .Uint && (num.kind != .Int || i64(num.bits) < 0)) || num.bits != 1 {
			continue
		}
		nv, vok := tape.node_number(t.w.doc, at)
		if !vok {
			return false
		}
		sec, nsec, eok := spell.epoch_to_sec_nsec(nv)
		if !eok {
			return false
		}
		buf: [32]u8 = ---
		n, fok := spell.put_rfc3339_utc_sec(buf[:], sec, nsec)
		if !fok {
			return false
		}
		t.tag_num_used += 1
		put_datetime(t, buf[:n], .Datetime)
		return true
	}
	return false
}

// Accounts `.Tag`/`.Tag_Number` facts on a date-time node that TOML spells natively.
@(private = "file")
account_date_tags :: proc(t: ^Writing, at: tape.Node_Index, dk: tape.Date_Kind) {
	for f in tape.facts_of(t.w.doc, at) {
		if f.kind == .Tag_Number {
			if num, nok := tape.fact_number(t.w.doc, f); nok && num.kind == .Int && i64(num.bits) == -1 {
				t.tag_num_used += 1
			}
		} else if f.kind == .Tag {
			body := string(tape.fact_body(t.w.doc, f))
			if tape.is_yaml_timestamp_tag(body) || tape.date_kind_from_tag(body, true) == dk {
				t.tag_used += 1
			}
		}
	}
}

// Writes the scalar at `at`. False with `w.err` set when TOML has no spelling for it.
@(private)
put_scalar :: proc(t: ^Writing, at: tape.Node_Index) -> bool #no_bounds_check {
	n := t.w.nodes[at]
	#partial switch n.kind {
	case .True:
		write.put(t.out, transmute([]u8)string("true"))
	case .False:
		write.put(t.out, transmute([]u8)string("false"))
	case .Number:
		if t.toml && (n.spelling & tape.NUMBER_KIND) == u16(Number_Spelling.Plain) && !t.has_fact_tags && .Held not_in t.w.doc.flags {
			write.put(t.out, t.w.doc.src[n.lo:][:n.n])
			return t.w.err == nil && t.out.err == nil
		}
		if t.has_fact_tags && put_epoch_datetime(t, at) {
			return t.w.err == nil && t.out.err == nil
		}
		return put_number(t, at)
	case .Bytes:
		encoded, ok := write.bytes_base64(&t.w, at)
		if !ok {
			return false
		}
		_ = spell_basic_out(t.out, nil, encoded, false, false, true)
	case .String, .Plain:
		if t.toml && (n.spelling & SPELLING_CLEAN_QUOTED) == SPELLING_CLEAN_QUOTED && !t.has_fact_tags && .Held not_in t.w.doc.flags {
			write.put(t.out, t.w.doc.src[n.lo - 1 : n.lo + u64(n.n) + 1])
			return t.w.err == nil && t.out.err == nil
		}
		if dk := tape.date_kind(t.w.doc, at); dk != .None {
			s, ok := write.text_of(&t.w, at)
			if !ok {
				return false
			}
			b := transmute([]u8)s
			if t.toml {
				if t.has_fact_tags {
					account_date_tags(t, at, dk)
				}
				put_datetime(t, b, dk)
				return t.w.err == nil && t.out.err == nil
			}
			out_b := b
			norm_buf: [128]u8 = ---
			valid := tape.Date_Kind(spell.classify_toml_datetime(s, true)) == dk
			if !valid {
				if nn, ht, ho, nok := spell.normalize_yaml_timestamp(norm_buf[:], s); nok {
					got := tape.Date_Kind.Local_Date if !ht else (.Datetime if ho else .Local_Datetime)
					if got == dk {
						out_b = norm_buf[:nn]
						valid = true
					}
				}
			}
			if valid {
				if t.has_fact_tags {
					account_date_tags(t, at, dk)
				}
				put_datetime(t, out_b, dk)
				return t.w.err == nil && t.out.err == nil
			}
			t.skipped += {.Tag}
			return put_string(t, s, tape.style(t.w.doc, at) if t.styled else .None)
		}
		s, ok := write.text_of(&t.w, at)
		if !ok {
			return false
		}
		if t.has_fact_tags {
			if dk, is_dt := fact_datetime(t, at, s); is_dt {
				put_datetime(t, transmute([]u8)s, dk)
				return t.w.err == nil && t.out.err == nil
			}
		}
		return put_string(t, s, tape.style(t.w.doc, at) if t.styled else .None)
	case:
		return refuse(t, at)
	}
	return t.w.err == nil && t.out.err == nil
}

// Writes the number at `at`: in the base a TOML document wrote it in, and an infinite or not-a-number float as `inf`
// and `nan`.
@(private = "file")
put_number :: proc(t: ^Writing, at: tape.Node_Index) -> bool {
	buf: [write.NUMBER_ROOM]u8 = ---
	base := 0
	value: spell.Number
	need_val := true
	if t.toml {
		#partial switch Number_Spelling(t.w.nodes[at].spelling & tape.NUMBER_KIND) {
		case .Plain, .Decimal: need_val = false
		case .Hex:             base = 16
		case .Octal:           base = 8
		case .Binary:          base = 2
		}
	} else {
		st := tape.style(t.w.doc, at) if t.styled else .None
		base = 16 if st == .Hex else 8 if st == .Octal else 2 if st == .Binary else 0
	}
	if need_val {
		value, _ = tape.node_number(t.w.doc, at)
	}
	if value.kind == .Float {
		if f := transmute(f64)value.bits; math.is_nan(f) || math.is_inf(f) {
			if !t.toml && math.is_inf(f, 0) {
				if s, ok := write.number_text(&t.w, at, &buf); ok {
					// A foreign integer whose f64 overflowed to +/-Inf (e.g. >308-digit YAML integer) must be refused
					// rather than corrupted to `inf`/`-inf`; only float spellings (`1e400`) may write verbatim.
					if !strings.contains_any(s, ".eE") {
						return refuse(t, at)
					}
					put_str(t, s)
					return true
				}
			}
			put_str(t, "nan" if math.is_nan(f) else "inf" if f > 0 else "-inf")
			return true
		}
	}
	if base != 0 && (value.kind == .Uint && value.bits <= u64(max(i64)) || value.kind == .Int && i64(value.bits) >= 0) {
		put_str(t, "0x" if base == 16 else "0o" if base == 8 else "0b")
		put_str(t, strconv.write_bits(buf[:], value.bits, base, false, 64, spell.HEX_LOWER, {}))
		return true
	}
	if t.toml && Number_Spelling(t.w.nodes[at].spelling & tape.NUMBER_KIND) == .Decimal {
		raw := tape.span_bytes(t.w.doc, t.w.nodes[at].lo, t.w.nodes[at].n)
		// Preserve TOML decimal float digits verbatim (stripping `_` and leading `+`) so high-precision
		// floats never round through f64; integers (including `-0`) still normalize via `write.number_text`.
		if strings.contains_any(string(raw), ".eE") {
			clear(&t.tmp)
			for c, i in raw {
				if c == '_' || (i == 0 && c == '+') {
					continue
				}
				if !push_val(t, &t.tmp, c) {
					return false
				}
			}
			write.put(t.out, t.tmp[:])
			return t.w.err == nil && t.out.err == nil
		}
	}
	s, ok := write.number_text(&t.w, at, &buf)
	if !ok || !t.toml && (!tape.is_json_number(transmute([]u8)s) || value.kind != .Int && !strings.contains_any(s, ".eE")) {
		return refuse(t, at)
	}
	put_str(t, s)
	return true
}

@(private)
refuse :: proc(t: ^Writing, at: tape.Node_Index) -> bool {
	if t.w.err == nil {
		t.w.err = write.Refused{at, .No_Spelling}
	}
	return false
}
