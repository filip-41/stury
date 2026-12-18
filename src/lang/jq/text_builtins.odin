package jq

import "core:math"
import "stury:lib/query"

// stury's builtins beyond jq 1.8.2: digests, codes, identifiers, URLs, query strings, logfmt, number formats, IP
// addresses, JSON Pointers, graphemes, statistics, sets and row reshaping.

// Raises the words `parts` joined.
@(private)
raise_joined :: proc(m: ^Machine, parts: ..string) -> query.Status {
	return query.raise_text(m.h, ..parts)
}

// sha1, sha256, sha512, md5 and crc32.
@(private)
v_digest :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	s: string
	if query.is_text(x) {
		s = query.text_of(x)
	} else if query.is_bytes(x) {
		s = string(query.bytes_of(x))
	} else {
		return query.NULL, raise_joined(m, b.name, " input must be a string")
	}
	switch b.name {
	case "sha1":
		return query.digest_hex(m.h, s, .Sha1)
	case "sha256":
		return query.digest_hex(m.h, s, .Sha256)
	case "sha512":
		return query.digest_hex(m.h, s, .Sha512)
	case "md5":
		return query.digest_hex(m.h, s, .Md5)
	}
	return query.int_value(i64(query.crc32(s))), .Ok
}

// hmac_sha256(key) and hmac_sha512(key).
@(private)
v_hmac :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	if !query.is_text(x) {
		return query.NULL, raise_joined(m, b.name, " input must be a string")
	}
	if !query.is_text(args[0]) {
		return query.NULL, raise_joined(m, b.name, " key must be a string")
	}
	return query.hmac_hex(m.h, query.text_of(x), query.text_of(args[0]), .Sha256 if b.name == "hmac_sha256" else .Sha512)
}

// hex_encode, hex_decode, base64url_encode and base64url_decode.
@(private)
v_text_code :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	is_encode := b.name == "hex_encode" || b.name == "base64url_encode"
	s: string
	if query.is_text(x) {
		s = query.text_of(x)
	} else if is_encode && query.is_bytes(x) {
		s = string(query.bytes_of(x))
	} else {
		return query.NULL, raise_joined(m, b.name, " input must be a string")
	}
	switch b.name {
	case "hex_encode":
		return query.encode_hex(m.h, s)
	case "base64url_encode":
		return query.encode_base(m.h, s, .Base64_Url, false)
	case "hex_decode":
		v, ok := query.decode_hex(m.h, s) or_return
		if !ok {
			return query.NULL, raise_typed(m, x, " is not valid hex data")
		}
		return v, .Ok
	}
	v, fault := query.decode_base(m.h, s, .Base64_Url) or_return
	if fault != .None {
		return query.NULL, raise_typed(m, x, base_fault_text(fault, "base64"))
	}
	return v, .Ok
}

// uuid_v4 and uuid_v7, from the hooks' random bytes and time.
@(private)
v_uuid :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	host: ^query.Embed_Host = &m.hooks.host if m.hooks != nil else nil
	v: query.Value
	ok: bool
	if b.name == "uuid_v7" {
		v, ok = query.uuid_v7(m.h, host) or_return
	} else {
		v, ok = query.uuid_v4(m.h, host) or_return
	}
	if !ok {
		return query.NULL, raise_joined(m, b.name, "/0 not implemented on this platform")
	}
	return v, .Ok
}

// parse_url, parse_query_string and parse_logfmt.
@(private)
v_parse_text :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	if !query.is_text(x) {
		out := make([dynamic]u8, m.h.allocator)
		defer delete(out)
		typed(m.h, &out, x)
		append(&out, " cannot be parsed by ")
		append(&out, b.name)
		append(&out, ", only a string")
		return query.NULL, raise_owned_text(m, string(out[:]))
	}
	switch b.name {
	case "parse_url":
		return query.parse_url(m.h, x)
	case "parse_query_string":
		return query.parse_query_string(m.h, x)
	}
	return query.parse_logfmt(m.h, x)
}

// numfmt(spec).
@(private)
v_numfmt :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	if query.type_of(x) != .Number {
		return query.NULL, raise_typed(m, x, " number required")
	}
	return query.number_format(m.h, x, args[0])
}

// ip_valid, ip_class, ip_canonical and ip_in_cidr(cidr).
@(private)
v_address :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	if b.name == "ip_valid" {
		return query.bool_value(query.ip_valid(x)), .Ok
	}
	if !query.is_text(x) {
		return query.NULL, raise_typed(m, x, " cannot be read as an IP address, only a string")
	}
	switch b.name {
	case "ip_class":
		return query.ip_class(m.h, x)
	case "ip_canonical":
		return query.ip_canonical(m.h, x)
	}
	in_network := query.ip_in_cidr(m.h, x, args[0]) or_return
	return query.bool_value(in_network), .Ok
}

// _pointer_tokens(ptr), the tokens of `json_pointer`, and _pointer_index, a token as the index it names or null.
@(private)
v_pointer :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	if b.name == "_pointer_tokens" {
		return query.pointer_tokens(m.h, args[0])
	}
	if !query.is_text(x) {
		return query.NULL, .Ok
	}
	if i, ok := query.pointer_index(query.text_of(x)); ok {
		return query.int_value(i), .Ok
	}
	return query.NULL, .Ok
}

// graphemes, grapheme_length, grapheme_slice(from) and grapheme_slice(from; to).
@(private)
v_grapheme :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	if !query.is_text(x) {
		return query.NULL, raise_joined(m, b.name, " input must be a string")
	}
	s := query.text_of(x)
	switch b.name {
	case "grapheme_length":
		return query.int_value(i64(query.grapheme_count(s))), .Ok
	case "graphemes":
		v, ok := query.grapheme_split(m.h, s)
		if !ok {
			return query.NULL, .Error
		}
		return v, .Ok
	}
	// grapheme_slice(from) / grapheme_slice(from; to)
	lo, ok_lo := grapheme_bound(args[0], 0, false)
	if !ok_lo {
		return query.NULL, raise_text(m, "grapheme_slice bounds must be integers or null")
	}
	hi := max(int)
	if len(args) == 2 {
		ok_hi: bool
		hi, ok_hi = grapheme_bound(args[1], max(int), true)
		if !ok_hi {
			return query.NULL, raise_text(m, "grapheme_slice bounds must be integers or null")
		}
	}
	sub := query.grapheme_slice(s, lo, hi)
	if len(sub) == len(s) {
		return query.retain(x), .Ok
	}
	return query.text_value(m.h, sub)
}

@(private = "file")
grapheme_bound :: proc(v: query.Value, def: int, is_hi: bool) -> (int, bool) {
	t := query.type_of(v)
	if t == .Null || t == .Absent {
		return def, true
	}
	if t != .Number {
		return 0, false
	}
	if i, ok := query.as_i64(v); ok {
		if i < i64(min(int)) {
			return min(int), true
		}
		if i > i64(max(int)) {
			return max(int), true
		}
		return int(i), true
	}
	f := query.as_f64(v)
	if math.is_nan(f) {
		return def, true
	}
	r := math.ceil(f) if is_hi else math.floor(f)
	if r <= f64(min(int) / 2) {
		return min(int), true
	}
	if r >= f64(max(int) / 2) {
		return max(int), true
	}
	return int(r), true
}

// avg, variance, stddev, median, iqr, quantile, frequency.
@(private)
v_statistic :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	switch b.name {
	case "avg":
		return query.mean(m.h, x)
	case "variance":
		return query.variance(m.h, x)
	case "stddev":
		return query.stddev(m.h, x)
	case "median":
		return query.median(m.h, x)
	case "iqr":
		return query.iqr(m.h, x)
	case "quantile":
		return query.quantile(m.h, x, args[0])
	}
	return query.frequency(m.h, x)
}

// union, intersect, except.
@(private)
v_set :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	op := query.Set_Op.Union
	switch b.name {
	case "intersect":
		op = .Intersect
	case "except":
		op = .Except
	}
	return query.set_of(m.h, x, args[0], op)
}

// fill_forward, melt, pivot.
@(private)
v_reshape :: proc(m: ^Machine, b: ^Builtin, x: query.Value, args: []query.Value) -> (res: query.Value, status: query.Status) {
	switch b.name {
	case "fill_forward":
		return query.fill_missing(m.h, x, backward = false)
	case "pivot":
		return query.pivot(m.h, x, args[0], args[1], args[2])
	}
	if len(args) == 1 {
		return query.melt(m.h, x, args[0], query.text_borrowed("variable"), query.text_borrowed("value"))
	}
	return query.melt(m.h, x, args[0], args[1], args[2])
}
