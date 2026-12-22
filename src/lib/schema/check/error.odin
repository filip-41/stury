// Structured validation errors, sink, result, and options for schema checks.
package check

import "base:runtime"
import "core:mem"
import base_sort "stury:lib/base/sort"
import "core:strings"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

Error_Kind :: rules.Error_Kind

Check_Error :: struct {
	kind:              Error_Kind,
	at:                u64,
	instance_location: string,
	keyword_location:  string,
	keyword:           string,
	expected:          string,
	path:              []tape.Step,
	keyword_path:      []tape.Step,
	walk_err:          tape.Error,
}

// Collects every validation failure of a check. Entry strings and steps live in `arena` and die with `sink_clear` or
// `sink_destroy`. A zero `Sink` takes the checker's allocator on first use. A copied `Sink` shares the arena, so only
// one copy is destroyed.
Sink :: struct {
	entries:    [dynamic]Check_Error,
	max_errors: int, // 0 = unlimited; caps retained top-level (non-buffering) entries to prevent unbounded memory growth
	using _:    rules.Sink_Base,
}

// With a sink, `err` is the sink's first entry after ordering and lives in the sink's arena. Without one, `err` is the
// first failure in walk order and its strings live in `arena`, which `result_destroy` frees.
Result :: struct {
	valid:     bool,
	err:       Check_Error,
	allocator: runtime.Allocator,
	arena:     ^mem.Dynamic_Arena,
}

Compile_Error :: struct {
	kind:    Error_Kind,
	keyword: string,
}

// `dups` and `budget` as in `tape.Options`. `scratch` holds what a check frees before it returns. With a sink, a failed
// `oneOf` or `anyOf` is one entry at its keyword; `arm_errors` adds the errors of every failed arm, and `best_match`
// scores each failed arm to report only the closest matching branch's failures. `skip_formats` exempts listed string
// formats from format assertion.
Options :: struct {
	dups:         tape.Duplicates,
	arm_errors:   bool,
	best_match:   bool,
	skip_formats: rules.String_Formats,
	budget:       tape.Budget,
	format:       tape.Format_Options,
	scratch:      runtime.Allocator,
	seed:         u64,
}

sink_init :: proc(s: ^Sink, allocator := context.allocator) {
	s^ = {}
	_ = sink_ensure(s, allocator)
}

sink_destroy :: proc(s: ^Sink) {
	if s == nil { return }
	delete(s.entries)
	rules.sink_base_destroy(s)
	s^ = {}
}

sink_clear :: proc(s: ^Sink) {
	if s == nil { return }
	clear(&s.entries)
	rules.sink_base_reset(s)
}

// Appends `e` to `s`, cloning its strings and steps into the sink arena so
// the entry lives as long as the sink. Separate validation passes that run
// beside the checker (its entry strings die with the arena) report through
// here. False when allocation failed (`s.oom` is then set).
sink_push_error :: proc(s: ^Sink, e: Check_Error) -> bool {
	if s == nil { return false }
	if s.max_errors > 0 && len(s.entries) >= s.max_errors { return true }
	arena := sink_ensure(s, context.allocator)
	entry := e
	p_err, kp_err, il_err, kl_err, kw_err, ex_err: runtime.Allocator_Error
	entry.path, p_err = tape.clone_steps(e.path, arena)
	entry.keyword_path, kp_err = tape.clone_steps(e.keyword_path, arena)
	entry.instance_location, il_err = strings.clone(e.instance_location, arena)
	entry.keyword_location, kl_err = strings.clone(e.keyword_location, arena)
	entry.keyword, kw_err = strings.clone(e.keyword, arena)
	entry.expected, ex_err = strings.clone(e.expected, arena)
	if p_err != nil || kp_err != nil || il_err != nil || kl_err != nil || kw_err != nil || ex_err != nil {
		s.oom = true
		return false
	}
	if bo, ok := e.walk_err.(tape.Bad_Option); ok && len(bo.option) > 0 {
		opt_cp, oerr := strings.clone(bo.option, arena)
		if oerr != nil {
			s.oom = true
			return false
		}
		entry.walk_err = tape.Bad_Option{option = opt_cp}
	}
	if _, err := append(&s.entries, entry); err != nil {
		s.oom = true
		return false
	}
	return true
}

@(private)
sink_ensure :: proc(s: ^Sink, fallback: runtime.Allocator) -> runtime.Allocator {
	a, bound := rules.sink_base_ensure(s, fallback)
	if bound { s.entries.allocator = fallback }
	return a
}

// Drops the entries past the first `count`, keeping their strings in the arena, without a context.
@(private)
sink_restore :: proc "contextless" (s: ^Sink, count: int) {
	if s != nil && count < len(s.entries) { (^runtime.Raw_Dynamic_Array)(&s.entries).len = count }
}

result_destroy :: proc(r: ^Result) {
	if r == nil { return }
	if r.arena != nil {
		mem.dynamic_arena_destroy(r.arena)
		free(r.arena, r.allocator)
	}
	r^ = {}
}

@(private)
keyword_of_kind :: proc "contextless" (kind: Error_Kind, l: ^rules.Leaf, members: bool) -> string {
	#partial switch kind {
	case .Wrong_Kind:        return "type"
	case .Not_Allowed:       return "false"
	case .Below_Minimum:     return "exclusiveMinimum" if l != nil && l.minimum.exclusive else "minimum"
	case .Above_Maximum:     return "exclusiveMaximum" if l != nil && l.maximum.exclusive else "maximum"
	case .Not_Multiple:      return "multipleOf"
	case .Too_Short:         return "minLength"
	case .Too_Long:          return "maxLength"
	case .No_Match, .Pattern_Undecided: return "pattern"
	case .Bad_Format:        return "format"
	case .Too_Few:           return "minProperties" if members else "minItems"
	case .Too_Many:          return "maxProperties" if members else "maxItems"
	case .Not_Unique:        return "uniqueItems"
	case .Not_A_Member:      return "const" if l != nil && .Constant in l.flags else "enum"
	case .Missing_Field:     return "required"
	case .No_Arm:            return "anyOf"
	case .Many_Arms:         return "oneOf"
	case .Duplicate_Key:     return "duplicateKey"
	case .Foreign_Key:       return "foreignKey"
	}
	return ""
}

@(private)
order_entries :: proc(sink: ^Sink, from: int) {
	if sink == nil || len(sink.entries) - from <= 1 { return }
	base_sort.stable_by(sink.entries[from:], proc(a, b: Check_Error) -> bool {
		if a.at != b.at { return a.at < b.at }
		if c := strings.compare(a.instance_location, b.instance_location); c != 0 { return c < 0 }
		if c := strings.compare(a.keyword_location, b.keyword_location); c != 0 { return c < 0 }
		if a.kind != b.kind { return a.kind < b.kind }
		return strings.compare(a.expected, b.expected) < 0
	})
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
MESSAGES := [Error_Kind]Message {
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
error_message_parts :: proc "contextless" (e: Check_Error) -> (prefix, detail: string, quoted: bool) {
	if e.kind == .No_Arm && e.expected != "" {
		if e.keyword == "oneOf" {
			return "value did not match any branch of oneOf; closest: ", e.expected, false
		}
		return "value did not match any branch of anyOf; closest: ", e.expected, false
	}
	if e.kind == .Missing_Field && e.keyword == "sequence" {
		return "missing required element", e.expected, e.expected != ""
	}
	if e.kind == .Not_Allowed && e.keyword == "sequence" {
		if e.expected != "" {
			return "expected element", e.expected, true
		}
		return "unexpected element", "", false
	}
	if e.kind == .Not_Allowed && e.keyword == "check" && e.expected != "" {
		return "check constraint failed: ", e.expected, false
	}
	if e.kind == .Foreign_Key && e.expected != "" {
		return "foreign key constraint failed: ", e.expected, false
	}
	if e.kind == .Not_Unique && (e.keyword == "primaryKey" || e.keyword == "uniqueKeys") {
		base := "duplicate primary key value" if e.keyword == "primaryKey" else "duplicate unique key value"
		if e.expected != "" {
			return "duplicate primary key value: " if e.keyword == "primaryKey" else "duplicate unique key value: ", e.expected, false
		}
		return base, "", false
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
error_message_alloc :: proc(prefix, detail: string, quoted, has_actual: bool, actual_type: string, allocator: runtime.Allocator) -> (string, runtime.Allocator_Error) {
	if detail == "" && !has_actual {
		out, err := strings.clone(prefix, allocator)
		if err != nil || (len(prefix) > 0 && len(out) < len(prefix)) { return "", .Out_Of_Memory }
		return out, nil
	}
	parts: [5]string
	n := 1
	parts[0] = prefix
	if quoted {
		parts[n] = " \""
		parts[n + 1] = detail
		parts[n + 2] = "\""
		n += 3
	} else {
		parts[n] = detail
		n += 1
	}
	if has_actual {
		parts[n] = ", got "
		parts[n + 1] = actual_type
		n += 2
	}
	out, err := strings.concatenate(parts[:n], allocator)
	if err != nil || len(out) == 0 { return "", .Out_Of_Memory }
	return out, nil
}

// Formats `e` into stack buffer `buf` when it fits (`owned = false`), falling back to `allocator` (`owned = true`).
// When `e.kind == .Wrong_Kind` and `actual_type != ""`, appends `", got <actual_type>"`.
@(require_results)
error_message_buf :: proc(e: Check_Error, buf: []u8, allocator := context.allocator, actual_type := "") -> (string, bool, runtime.Allocator_Error) {
	prefix, detail, quoted := error_message_parts(e)
	has_actual := e.kind == .Wrong_Kind && actual_type != ""
	if detail == "" && !has_actual { return prefix, false, nil }
	need := len(prefix) + len(detail) + (3 if quoted else 0) + (len(", got ") + len(actual_type) if has_actual else 0)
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
		if has_actual {
			n += copy(buf[n:], ", got ")
			n += copy(buf[n:], actual_type)
		}
		return string(buf[:n]), false, nil
	}
	msg, err := error_message_alloc(prefix, detail, quoted, has_actual, actual_type, allocator)
	return msg, err == nil, err
}

// The message of `e`, owned by the caller. When `e.kind == .Wrong_Kind` and `actual_type != ""`,
// appends `", got <actual_type>"`.
@(require_results)
error_message :: proc(e: Check_Error, allocator := context.allocator, actual_type := "") -> (string, runtime.Allocator_Error) {
	prefix, detail, quoted := error_message_parts(e)
	return error_message_alloc(prefix, detail, quoted, e.kind == .Wrong_Kind && actual_type != "", actual_type, allocator)
}
