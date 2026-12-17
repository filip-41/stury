package cbor

import "core:strconv"
import "stury:lib/base/spell"
import "stury:lib/core/tape"
import "stury:lib/ops/write"

// Scalar, bignum, folded-number, float, raw-bytes, and cross-format text-tag encoders for CBOR writers.

// Writes the head of major type `major` with argument `arg`, in as few bytes as hold it.
@(private)
put_head :: #force_inline proc(out: ^write.Out, major: u8, arg: u64) #no_bounds_check {
	if p := write.room(out, 9); p != nil {
		out.cursor += cbor_put_head(p, major, arg)
	}
}

// Writes `f` as the narrowest float that holds it: binary16, binary32 or binary64, and a NaN as `f97e00`.
@(private)
put_float :: #force_inline proc(out: ^write.Out, f: f64) #no_bounds_check {
	if p := write.room(out, 9); p != nil {
		out.cursor += cbor_put_f64(p, f)
	}
}

// Writes a CBOR `.Bytes` payload `span` (definite or indefinite) as one definite byte string, preserving raw bytes even for
// map keys whose `node_text` reads as base64.
@(private)
put_cbor_bytes :: proc(out: ^write.Out, span: []u8, indef: bool) {
	if !indef {
		put_head(out, 2, u64(len(span)))
		write.put(out, span)
		return
	}
	r := Text_Run{src = span, next = 0, last = u64(len(span)), mode = .Bytes}
	total: u64
	for chunk in text_next(&r) {
		total += u64(len(chunk))
	}
	put_head(out, 2, total)
	r2 := Text_Run{src = span, next = 0, last = u64(len(span)), mode = .Bytes}
	for chunk in text_next(&r2) {
		write.put(out, chunk)
	}
}

// Writes the scalar at node `at`. False with `w.err` set when it has no spelling or memory is refused.
@(private)
put_scalar :: proc(out: ^write.Out, w: ^write.Tree, at: tape.Node_Index, strict, folded_tag_emitted: bool) -> bool {
	t := w.nodes[at]
	#partial switch t.kind {
	case .Null:
		write.put_byte(out, 0xF6)
	case .False:
		write.put_byte(out, 0xF4)
	case .True:
		write.put_byte(out, 0xF5)
	case .Number:
		return put_number(out, w, at, t, strict, folded_tag_emitted)
	case .Bytes:
		if read_as_cbor(w.doc) {
			put_cbor_bytes(out, tape.span_bytes(w.doc, t.lo, t.n), t.spelling & STR_INDEF != 0)
			return true
		}
		if t.role == .Value && t.spelling & tape.SPELLING_DECODE != 0 {
			s, ok := write.text_of(w, at)
			if !ok {
				return false
			}
			put_head(out, 2, u64(len(s)))
			write.put(out, transmute([]u8)s)
			return true
		}
		span := tape.span_bytes(w.doc, t.lo, t.n)
		put_head(out, 2, u64(len(span)))
		write.put(out, span)
	case .String, .Plain:
		s, ok := write.text_of(w, at)
		if !ok {
			return false
		}
		put_head(out, 3, u64(len(s)))
		write.put(out, transmute([]u8)s)
	}
	return true
}

// CBOR tag number (2..5) corresponding to a folded number kind.
@(private)
folded_tag_of :: #force_inline proc "contextless" (kind: u16) -> u64 {
	switch kind {
	case NUMBER_BIG:          return 2
	case NUMBER_BIG_NEGATIVE: return 3
	case NUMBER_DECIMAL:      return 4
	case NUMBER_BIGFLOAT:     return 5
	}
	return 2
}

// Re-encodes a CBOR bignum payload `span` (definite or indefinite byte string) into preferred form: an integer head if
// its stripped magnitude fits 64 bits, else tag 2/3 with a definite byte string with no leading zero bytes.
@(private = "file")
put_cbor_bignum :: proc(out: ^write.Out, span: []u8, negative: bool) {
	r := string_run(span)
	total := 0
	arg: u64
	for chunk in text_next(&r) {
		for b in chunk {
			if total == 0 && b == 0 {
				continue
			}
			if total < 8 {
				arg = arg << 8 | u64(b)
			}
			total += 1
		}
	}
	if total <= 8 {
		put_head(out, 1 if negative else 0, arg)
		return
	}
	put_head(out, 6, 3 if negative else 2)
	put_head(out, 2, u64(total))
	r2 := string_run(span)
	started := false
	for chunk in text_next(&r2) {
		if started {
			write.put(out, chunk)
			continue
		}
		for b, i in chunk {
			if b != 0 {
				started = true
				write.put(out, chunk[i:])
				break
			}
		}
	}
}

// Re-encodes a CBOR folded number (bignum, decimal fraction or bigfloat) in preferred definite form.
@(private)
put_cbor_folded :: proc(out: ^write.Out, span: []u8, kind: u16) {
	switch kind {
	case NUMBER_BIG, NUMBER_BIG_NEGATIVE:
		put_cbor_bignum(out, span, kind == NUMBER_BIG_NEGATIVE)
	case NUMBER_DECIMAL, NUMBER_BIGFLOAT:
		put_head(out, 6, 5 if kind == NUMBER_BIGFLOAT else 4)
		write.put_byte(out, 0x82)
		_, m, emajor, earg := fraction_parts(span)
		put_head(out, emajor, earg)
		if m[0] >> 5 <= 1 {
			mmajor, marg, _ := head_of(m)
			put_head(out, mmajor, marg)
		} else {
			_, mtag, mhl := head_of(m)
			put_cbor_bignum(out, m[mhl:], mtag == 3)
		}
	}
}

@(private = "file")
put_number :: proc(out: ^write.Out, w: ^write.Tree, at: tape.Node_Index, t: tape.Node, strict, folded_tag_emitted: bool) -> bool {
	if read_as_cbor(w.doc) && t.n > 0 {
		span := tape.span_bytes(w.doc, t.lo, t.n)
		nk := t.spelling & tape.NUMBER_KIND
		switch nk {
		case NUMBER_INT:
			if len(span) == 1 || !strict {
				write.put(out, span)
			} else {
				major, arg := cbor_int_head(raw_data(span), u32(len(span)))
				put_head(out, major, arg)
			}
			return true
		case NUMBER_FLOAT:
			put_float(out, transmute(f64)float_bits(span))
			return true
		case NUMBER_BIG, NUMBER_BIG_NEGATIVE, NUMBER_DECIMAL, NUMBER_BIGFLOAT:
			if !strict {
				if !folded_tag_emitted {
					put_head(out, 6, folded_tag_of(nk))
				}
				write.put(out, span)
			} else {
				put_cbor_folded(out, span, nk)
			}
			return true
		}
	}
	n, ok := tape.node_number(w.doc, at)
	if ok {
		switch n.kind {
		case .Int:
			if i64(n.bits) < 0 {
				put_head(out, 1, ~n.bits)
			} else {
				put_head(out, 0, n.bits)
			}
			return true
		case .Uint:
			put_head(out, 0, n.bits)
			return true
		case .Float:
			// A whole number past 64 bits (>= 19 decimal digits) reads as the nearest float, and is written by its text.
			if t.n >= 19 {
				buf: [write.NUMBER_ROOM]u8
				if text, spelled := write.number_text(w, at, &buf); spelled && is_integer_text(text) && put_bignum(out, text) {
					return true
				}
			}
			put_float(out, transmute(f64)n.bits)
			return true
		case .Wide:
		}
	}
	buf: [write.NUMBER_ROOM]u8
	text, spelled := write.number_text(w, at, &buf)
	if spelled && is_integer_text(text) && put_bignum(out, text) {
		return true
	}
	if w.err == nil {
		w.err = write.Refused{at, .No_Spelling}
	}
	return false
}

// Classifies a parsed strict number for bignum emission: `(true, true)` = emit as bignum,
// `(false, true)` = emit as normal int/uint/float, `(_, false)` = unspellable wide/oversized number.
@(private, require_results)
classify_bignum :: proc "contextless" (number: spell.Number, text: string) -> (is_bignum, ok: bool) {
	if number.kind != .Wide && !(number.kind == .Float && number.bits != 0x8000_0000_0000_0000) {
		return false, true
	}
	if !is_integer_text(text) {
		return false, number.kind == .Float
	}
	digits := text[1:] if len(text) > 0 && text[0] == '-' else text
	if len(digits) > 4096 {
		return false, false
	}
	return true, true
}

// Writes the integer `text` (an optional minus sign and digits) as a bignum, tag 2 or 3 and its magnitude as a byte
// string. False for any other text, for negative zero (which encodes as `-0.0` float), and past 4096 digits.
@(private)
put_bignum :: proc(out: ^write.Out, text: string) -> bool {
	negative := len(text) > 0 && text[0] == '-'
	digits := text[1:] if negative else text
	if len(digits) == 0 || len(digits) > 4096 {
		return false
	}
	// Base 10^9 limbs, most significant first, the first group padded with zeros on its left.
	limbs: [457]u32
	n := (len(digits) + 8) / 9
	lead := n * 9 - len(digits)
	nonzero := false
	for c, i in transmute([]u8)digits {
		if c < '0' || c > '9' {
			return false
		}
		d := u32(c - '0')
		nonzero ||= d != 0
		g := (i + lead) / 9
		limbs[g] = limbs[g] * 10 + d
	}
	// Negative zero (`"-0"`) cannot be represented as CBOR major type 1 / tag 3 (`-1 - n`); caller emits `-0.0`.
	if negative && !nonzero {
		return false
	}
	// The magnitude of -n is n - 1 in the encoding of tag 3.
	if negative {
		for i := n - 1; i >= 0; i -= 1 {
			if limbs[i] == 0 {
				limbs[i] = 999_999_999
			} else {
				limbs[i] -= 1
				break
			}
		}
	}
	// Divide by 256 until nothing is left, the remainders the bytes from the least significant.
	bytes: [1792]u8 = ---
	k := 0
	for {
		zero := true
		carry := u64(0)
		for i in 0 ..< n {
			cur := carry * 1_000_000_000 + u64(limbs[i])
			limbs[i] = u32(cur / 256)
			carry = cur % 256
			zero &&= limbs[i] == 0
		}
		bytes[k] = u8(carry)
		k += 1
		if zero {
			break
		}
	}
	// A magnitude that fits 64 bits is an integer head, as the preferred form has it.
	if k <= 8 {
		arg := u64(0)
		for i := k - 1; i >= 0; i -= 1 {
			arg = arg << 8 | u64(bytes[i])
		}
		put_head(out, 1 if negative else 0, arg)
		return true
	}
	put_head(out, 6, 3 if negative else 2)
	put_head(out, 2, u64(k))
	for i := k - 1; i >= 0; i -= 1 {
		write.put_byte(out, bytes[i])
	}
	return true
}

// Whether `text` is an optional minus sign followed by one or more ASCII digits.
@(private)
is_integer_text :: proc "contextless" (text: string) -> bool {
	digits := text[1:] if len(text) > 0 && text[0] == '-' else text
	if len(digits) == 0 {
		return false
	}
	for c in transmute([]u8)digits {
		if c < '0' || c > '9' {
			return false
		}
	}
	return true
}

// Cross-format text tags: tag 0 on a date-time's text (RFC 8949 section 3.4.1), tag 1004 on a full date (RFC 8943),
// and decimal tag numbers from CBOR documents.

@(private)
FULL_DATE_TAG :: 1004

// A tag waiting for its value, whose text decides whether it is written.
@(private)
Text_Tag :: struct {
	kind:   Text_Tag_Kind,
	number: u64, // of `.Number`
}

@(private = "file")
Text_Tag_Kind :: enum u8 {
	Number,    // written on any value
	Date_Time, // on a string that is a date-time with an offset
	Full_Date, // on a string that is a full date
	Timestamp, // on a string of either, as YAML's timestamp is both
}

// The tag a name stands for: a date-time's or full date's type as TOML spells them, YAML's timestamp in its short,
// verbatim and URI spellings, or the number of a tag in decimal. False for a tag CBOR has no spelling of.
@(private)
text_tag_of :: proc(name: string) -> (t: Text_Tag, ok: bool) {
	switch name {
	case "datetime":
		return {kind = .Date_Time}, true
	case "date-local":
		return {kind = .Full_Date}, true
	case "!!timestamp", "!<tag:yaml.org,2002:timestamp>", "tag:yaml.org,2002:timestamp":
		return {kind = .Timestamp}, true
	}
	n, parsed := strconv.parse_u64_of_base(name, 10)
	return {kind = .Number, number = n}, parsed && len(name) > 0
}

// Writes the heads of `tags`, in order, before the value whose text is `text`, the heads that value takes. Returns how
// many it wrote.
@(private)
put_text_tags :: proc(out: ^write.Out, tags: []Text_Tag, text: string) -> (written: int) {
	for t in tags {
		number: u64
		switch t.kind {
		case .Number:
			number = t.number
		case .Date_Time:
			if !spell.is_date_time(text) {
				continue
			}
		case .Full_Date:
			if !spell.is_full_date(text) {
				continue
			}
			number = FULL_DATE_TAG
		case .Timestamp:
			switch {
			case spell.is_date_time(text):
			case spell.is_full_date(text):
				number = FULL_DATE_TAG
			case:
				continue
			}
		}
		put_head(out, 6, number)
		written += 1
	}
	return
}
