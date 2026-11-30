// The JSON Schema 2020-12 Basic Output (§12.4.2) of a check's errors, as a document any format's writer spells.
// Zero `context.temp_allocator`, zero `core:os`, WASM-clean.
package schema

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/schema/check"
import "stury:lib/schema/rules"

// `file` is the name shown for the checked document. `truncated` marks `entries` as a prefix of the check's errors.
// `schema` is the schema's document: with it an entry whose keyword path passes a `$ref` gets the location in the target.
Report_Options :: struct {
	file:      string,
	truncated: bool,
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
	tw_key(&w, "valid"); tw_bool(&w, len(entries) == 0)
	if len(entries) > 0 {
		tw_key(&w, "errors")
		tw_open_array(&w)
		for e in entries {
			tw_open_object(&w)
			tw_key(&w, "valid"); tw_bool(&w, false)
			tw_key(&w, "keywordLocation"); tw_string(&w, e.keyword_location)
			base, prefix, rest, owned_base, located := absolute_base(uri, bases, opts.schema, e.keyword_path, allocator)
			if located {
				if abs, err := absolute_location(base, prefix, rest, allocator); err == nil {
					tw_key(&w, "absoluteKeywordLocation"); tw_string(&w, abs)
					delete(abs, allocator)
				} else {
					tw_fail(&w, err)
				}
			}
			delete(owned_base, allocator)
			tw_key(&w, "instanceLocation"); tw_string(&w, e.instance_location)
			if msg, err := error_message(e, allocator); err == nil {
				tw_key(&w, "error"); tw_string(&w, msg)
				delete(msg, allocator)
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
}

// The message of `e`, owned by the caller.
@(require_results)
error_message :: proc(e: check.Check_Error, allocator := context.allocator) -> (string, runtime.Allocator_Error) {
	m := MESSAGES[e.kind]
	detail: string
	switch m.detail {
	case .None:
	case .Expected, .Quoted_Expected: detail = e.expected
	case .Keyword:                    detail = e.keyword
	}
	if detail == "" { detail = m.fallback }
	if detail == "" { return strings.clone(m.prefix, allocator) }
	if m.detail == .Quoted_Expected { return strings.concatenate({m.prefix, " \"", detail, "\""}, allocator) }
	return strings.concatenate({m.prefix, detail}, allocator)
}

// The document, the fragment so far and the steps below it that `steps` is located by, or false when it has no absolute
// location. After a `$ref` it is the target's: the `$ref` is read from `schema` along `steps` and resolved against its
// base, and `owned_base` then holds the text of `doc` and `fragment` for the caller to free. A second `$ref` below the
// first, a target in another document and a target named by an anchor have none.
@(private = "file")
absolute_base :: proc(uri: string, bases: []rules.Base, schema: ^tape.Document, steps: []tape.Step, allocator: runtime.Allocator) -> (doc, fragment: string, rest: []tape.Step, owned_base: string, ok: bool) {
	doc, rest = base_of(uri, bases, steps)
	if doc == "" { return }
	if !through_ref(steps) { return doc, "", rest, "", true }
	doc, rest = "", nil
	if schema == nil { return }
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
			root, _, _ := strings.partition(uri, "#")
			if through_ref(rest) || whole != root || (frag != "" && frag[0] != '/') {
				delete(target, allocator)
				return
			}
			return whole, frag, rest, target, true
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
@(private)
base_of :: proc(uri: string, bases: []rules.Base, steps: []tape.Step) -> (base: string, rest: []tape.Step) {
	base, rest = uri, steps
	outer: for x in bases {
		if len(x.steps) > len(steps) || len(x.steps) <= len(steps) - len(rest) { continue }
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
	ptr := check.format_pointer(steps, allocator) or_return
	defer delete(ptr, allocator)
	b := strings.builder_make(0, len(base) + 1 + len(ptr), allocator) or_return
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
