// The JSON Schema 2020-12 Basic Output (§12.4.2) of a check's errors, as a document any format's writer spells.
package schema

import "base:runtime"
import "core:slice"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

// `file` is the name shown for the checked document. `truncated` marks `entries` as a prefix of the check's errors.
// `invalid` forces `"valid": false` even when `entries` is empty (e.g. capped by `--max-errors`).
// `schema` is the schema's document: with it an entry whose keyword path passes a `$ref` gets the location in the target.
Report_Options :: struct {
	file:      string,
	truncated: bool,
	invalid:   bool,
	schema:    ^tape.Document,
}

// The report of `entries`, owned by the caller and freed with `tape.destroy_document`. It is `valid` exactly when
// `entries` is empty, so a check that stopped early or ran out of memory reads as valid unless the caller passes what it
// kept. The caller's `opts.file` is spelled with U+FFFD for each byte that is not UTF-8. Strings from a document hold valid UTF-8
// and are written as they are.
@(require_results)
write_basic_report :: proc(
	entries: []check.Check_Error,
	uri: string,
	bases: []rules.Base = nil,
	opts := Report_Options{},
	allocator := context.allocator,
) -> (tape.Document, Error) {
	w: Token_Writer
	if !tw_start(&w, allocator) {
		return {}, make_error(.No_Memory, "", "out of memory", allocator = allocator)
	}
	tw_open_object(&w)
	if opts.file != "" { tw_key(&w, "file"); tw_text(&w, opts.file, allocator) }
	tw_key(&w, "valid"); tw_bool(&w, len(entries) == 0 && !opts.invalid && !opts.truncated)
	if len(entries) > 0 {
		tw_key(&w, "errors")
		tw_open_array(&w)
		msg_buf: [256]u8 = ---
		for e in entries {
			tw_open_object(&w)
			tw_key(&w, "valid"); tw_bool(&w, false)
			tw_key(&w, "keywordLocation"); tw_string(&w, e.keyword_location)
			base, prefix, rest, owned_base, owned_steps, located := absolute_base(uri, bases, opts.schema, e.keyword_path, allocator)
			if located {
				if abs, err := absolute_location(base, prefix, rest, allocator); err == nil {
					tw_key(&w, "absoluteKeywordLocation"); tw_string(&w, abs)
					delete(abs, allocator)
				} else {
					tw_fail(&w, err)
				}
			}
			delete(owned_base, allocator)
			delete(owned_steps, allocator)
			tw_key(&w, "instanceLocation"); tw_string(&w, e.instance_location)
			if msg, owned_msg, err := error_message_buf(e, msg_buf[:], allocator); err == nil {
				tw_key(&w, "error"); tw_string(&w, msg)
				if owned_msg { delete(msg, allocator) }
			} else {
				tw_fail(&w, err)
			}
			tw_close(&w)
		}
		tw_close(&w)
	}
	if opts.truncated { tw_key(&w, "truncated"); tw_bool(&w, true) }
	tw_close(&w)
	out, err := tw_finish(&w)
	if err != nil { return {}, make_error(.No_Memory, "", "out of memory", allocator = allocator) }
	return out, {}
}

@(private = "file")
Message_Detail :: enum u8 { None, Expected, Keyword, Quoted_Expected }

// `fallback` follows `prefix` when the detail source is empty, which is the case when the checker passes no `expected`.
@(private = "file")
Message :: struct {
	prefix, fallback: string,
	detail:           Message_Detail,
}

@(private = "file", rodata)
MESSAGES := [check.Error_Kind]Message {
	.None              = {"ok", "", .None},
	.Wrong_Kind        = {"expected ", "a different type", .Expected},
	.Not_Allowed       = {"value is not allowed", "", .None},
	.Below_Minimum     = {"number must be ", "at least minimum", .Expected},
	.Above_Maximum     = {"number must be ", "at most maximum", .Expected},
	.Not_Multiple      = {"number is not a multiple of divisor", "", .None},
	.Too_Short         = {"string must have ", "at least minLength characters", .Expected},
	.Too_Long          = {"string must have ", "at most maxLength characters", .Expected},
	.No_Match          = {"string does not match pattern", "", .None},
	.Pattern_Undecided = {"pattern match exceeded budget", "", .None},
	.Bad_Format        = {"string does not match format", "", .None},
	.Too_Few           = {"must have ", "at least minimum items", .Expected},
	.Too_Many          = {"must have ", "at most maximum items", .Expected},
	.Not_Unique        = {"array items must be unique", "", .None},
	.Not_A_Member      = {"value does not match ", "enum", .Keyword},
	.Missing_Field     = {"missing required property", "", .Quoted_Expected},
	.No_Arm            = {"value did not match any branch of ", "anyOf", .Keyword},
	.Many_Arms         = {"value matched more than one branch of oneOf", "", .None},
	.Duplicate_Key     = {"duplicate object key", "", .None},
	.Exceeded          = {"validation budget exceeded", "", .None},
	.Walk              = {"document walk error", "", .None},
	.No_Memory         = {"out of memory", "", .None},
	.Bad_Option        = {"invalid option", "", .None},
	.Unsupported       = {"unsupported schema feature", "", .None},
	.Foreign_Key       = {"foreign key constraint failed", "", .None},
}

@(private = "file", require_results)
clone_nonempty :: #force_inline proc(s: string, allocator: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	out, err := strings.clone(s, allocator)
	if err != nil || (len(s) > 0 && len(out) < len(s)) { return "", .Out_Of_Memory }
	return out, nil
}

@(private = "file", require_results)
error_message_parts :: proc "contextless" (e: check.Check_Error) -> (prefix, detail: string, quoted: bool) {
	if e.kind == .No_Arm && e.expected != "" {
		if e.keyword == "oneOf" {
			return "value did not match any branch of oneOf; closest: ", e.expected, false
		}
		return "value did not match any branch of anyOf; closest: ", e.expected, false
	}
	if e.kind == .Not_Allowed && e.keyword == "check" && e.expected != "" {
		return "check constraint failed: ", e.expected, false
	}
	if e.kind == .Foreign_Key && e.expected != "" {
		return "foreign key constraint failed: ", e.expected, false
	}
	if e.kind == .Not_Unique && e.keyword == "primaryKey" {
		if e.expected != "" {
			return "duplicate primary key value: ", e.expected, false
		}
		return "duplicate primary key value", "", false
	}
	if e.kind == .Not_Unique && e.keyword == "uniqueKeys" {
		if e.expected != "" {
			return "duplicate unique key value: ", e.expected, false
		}
		return "duplicate unique key value", "", false
	}
	if e.kind == .Not_Allowed && e.keyword == "false" {
		if len(e.keyword_path) > 0 {
			if last, ok := e.keyword_path[len(e.keyword_path) - 1].(tape.Name); ok {
				switch string(last) {
				case "additionalProperties":     return "additional property not allowed", "", false
				case "items", "additionalItems": return "item not allowed", "", false
				case "unevaluatedProperties":    return "unevaluated property not allowed", "", false
				case "unevaluatedItems":         return "unevaluated item not allowed", "", false
				}
			}
		}
		return "false schema", "", false
	}
	m := MESSAGES[e.kind]
	switch m.detail {
	case .None:
	case .Expected, .Quoted_Expected: detail = e.expected
	case .Keyword:                    detail = e.keyword
	}
	if detail == "" { detail = m.fallback }
	return m.prefix, detail, detail != "" && m.detail == .Quoted_Expected
}

@(private = "file", require_results)
error_message_buf :: proc(e: check.Check_Error, buf: []u8, allocator: runtime.Allocator) -> (string, bool, runtime.Allocator_Error) {
	prefix, detail, quoted := error_message_parts(e)
	if detail == "" { return prefix, false, nil }
	need := len(prefix) + len(detail) + (3 if quoted else 0)
	if need <= len(buf) {
		n := copy(buf, prefix)
		if quoted {
			n += copy(buf[n:], " \"")
			n += copy(buf[n:], detail)
			buf[n] = '"'
			n += 1
		} else {
			n += copy(buf[n:], detail)
		}
		return string(buf[:n]), false, nil
	}
	msg, err := error_message(e, allocator)
	return msg, err == nil, err
}

// The message of `e`, owned by the caller.
@(require_results)
error_message :: proc(e: check.Check_Error, allocator := context.allocator) -> (string, runtime.Allocator_Error) {
	prefix, detail, quoted := error_message_parts(e)
	if detail == "" { return clone_nonempty(prefix, allocator) }
	if quoted {
		out, err := strings.concatenate({prefix, " \"", detail, "\""}, allocator)
		if err != nil || len(out) == 0 { return "", .Out_Of_Memory }
		return out, nil
	}
	out, err := strings.concatenate({prefix, detail}, allocator)
	if err != nil || len(out) == 0 { return "", .Out_Of_Memory }
	return out, nil
}

// The document, the fragment so far and the steps below it that `steps` is located by, or false when it has no absolute
// location. Follows embedded `$id`s and resolved `$ref` targets recorded in `bases` (including cross-document `$ref`s,
// anchors, and chains), and falls back to reading `$ref` from `schema` when `bases` does not carry it.
@(private = "file")
absolute_base :: proc(uri: string, bases: []rules.Base, schema: ^tape.Document, steps: []tape.Step, allocator: runtime.Allocator) -> (doc, fragment: string, rest: []tape.Step, owned_base: string, owned_steps: []tape.Step, ok: bool) {
	root_doc, _, _ := strings.partition(uri, "#")
	cur_doc := root_doc
	in_root := true
	cur_steps := steps
	buf_a, buf_b: [dynamic]tape.Step
	buf_a.allocator, buf_b.allocator = allocator, allocator
	active_buf := 0
	defer {
		delete(buf_a)
		delete(buf_b)
	}

	MAX_HOPS :: 64
	for _ in 0 ..< MAX_HOPS {
		best := -1
		best_len := 0
		for x, idx in bases {
			if len(x.steps) == 0 || len(x.steps) > len(cur_steps) || len(x.steps) <= best_len { continue }
			if !((x.owner == "" && in_root) || (x.owner != "" && x.owner == cur_doc)) { continue }
			if uri == "" && strings.has_prefix(x.uri, "file://") { continue }
			matched := true
			for s, k in x.steps {
				if s != cur_steps[k] { matched = false; break }
			}
			if matched {
				best = idx
				best_len = len(x.steps)
			}
		}
		if best < 0 { break }
		x := bases[best]
		cur_doc = x.uri
		in_root = root_doc != "" && cur_doc == root_doc
		tail := cur_steps[len(x.steps):]
		if len(x.target) == 0 {
			cur_steps = tail
		} else {
			dst := &buf_b if active_buf == 1 else &buf_a
			clear(dst)
			if _, err := append(dst, ..x.target); err != nil { return }
			if _, err := append(dst, ..tail); err != nil { return }
			cur_steps = dst[:]
			active_buf = 2 if active_buf == 1 else 1
		}
	}

	if cur_doc != "" && !through_ref(cur_steps) {
		if active_buf != 0 && len(cur_steps) > 0 {
			cloned, cerr := slice.clone(cur_steps, allocator)
			if cerr != nil { return }
			owned_steps = cloned
			cur_steps = cloned
		}
		return cur_doc, "", cur_steps, "", owned_steps, true
	}

	// Fallback when `bases` did not record the `$ref` (e.g. a caller passed `bases = nil` with `opts.schema`).
	if uri == "" || schema == nil { return }
	at := tape.ROOT
	for step, i in steps {
		#partial switch v in step {
		case tape.Name:
			node, found := doc_member(schema, at, string(v))
			if !found { return }
			if string(v) != "$ref" { at = node; continue }
			text, text_ok := doc_node_string(schema, node, allocator)
			if !text_ok { return }
			defer delete(text, allocator)
			here, _ := base_of(uri, bases, steps[:i])
			target := uri_resolve(here, text, allocator)
			rest = steps[i + 1:]
			whole, _, frag := strings.partition(target, "#")
			if through_ref(rest) || whole == "" || (frag != "" && frag[0] != '/') {
				delete(target, allocator)
				return
			}
			return whole, frag, rest, target, nil, true
		case tape.Index:
			node, found := tape.element({doc = schema}, at, int(v))
			if found != .Found { return }
			at = node
		case:
			return
		}
	}
	return
}

// The deepest base that `steps` runs through wins, so the order of `bases` does not matter: a base replaces the current
// one only when it consumes more of `steps`.
@(private = "file")
base_of :: proc(uri: string, bases: []rules.Base, steps: []tape.Step) -> (base: string, rest: []tape.Step) {
	base, rest = uri, steps
	outer: for x in bases {
		if x.owner != "" || len(x.steps) > len(steps) || len(x.steps) <= len(steps) - len(rest) { continue }
		for s, k in x.steps { if s != steps[k] { continue outer } }
		base, rest = x.uri, steps[len(x.steps):]
	}
	return
}

// Whether `steps` passes a reference keyword, after which the location is in another resource. The step after a
// keyword that holds a map of schemas is a user's key, which may itself be named `$ref`, so it is skipped.
@(private)
through_ref :: proc(steps: []tape.Step) -> bool {
	for i := 0; i < len(steps); i += 1 {
		name, named := steps[i].(tape.Name)
		if !named { continue }
		switch string(name) {
		case "$ref", "$dynamicRef", "$recursiveRef": return true
		case "properties", "patternProperties", "$defs", "definitions", "dependentSchemas", "dependencies": i += 1
		}
	}
	return false
}

// `base`, `#`, `prefix` (an encoded fragment) and `steps` as a JSON Pointer percent-encoded for a URI fragment (RFC 3986), owned by the caller.
@(private = "file")
absolute_location :: proc(base, prefix: string, steps: []tape.Step, allocator: runtime.Allocator) -> (out: string, err: runtime.Allocator_Error) {
	ptr := tape.pointer_of(steps, allocator) or_return
	defer delete(ptr, allocator)
	b := strings.builder_make(0, len(base) + 1 + len(prefix) + len(ptr), allocator) or_return
	hex_digits := "0123456789ABCDEF"
	_, err = strings.write_string(&b, base)
	if err == nil { _, err = strings.write_byte(&b, '#') }
	if err == nil { _, err = strings.write_string(&b, prefix) }
	for c in transmute([]u8)ptr {
		if err != nil { break }
		if !fragment_escaped(c) {
			_, err = strings.write_byte(&b, c)
		} else {
			esc := [3]u8{'%', hex_digits[c >> 4], hex_digits[c & 0xF]}
			_, err = strings.write_bytes(&b, esc[:])
		}
	}
	if err != nil {
		strings.builder_destroy(&b)
		return "", err
	}
	return strings.to_string(b), nil
}

@(private = "file")
fragment_escaped :: proc "contextless" (c: u8) -> bool {
	switch c {
	case '"', '#', '%', '<', '>', '[', '\\', ']', '^', '`', '{', '|', '}': return true
	}
	return c <= ' ' || c >= 0x7f
}
