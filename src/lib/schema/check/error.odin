// Structured validation errors, sink, result, and options for schema checks.
package check

import "base:runtime"
import "core:mem"
import "core:slice"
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
	entries:     [dynamic]Check_Error,
	allocator:   runtime.Allocator,
	arena:       mem.Dynamic_Arena,
	arena_ready: bool,
	oom:         bool,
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
	scratch:      runtime.Allocator,
}

sink_init :: proc(s: ^Sink, allocator := context.allocator) {
	s^ = {allocator = allocator}
	s.entries.allocator = allocator
	mem.dynamic_arena_init(&s.arena, allocator, allocator)
	s.arena_ready = true
}

sink_destroy :: proc(s: ^Sink) {
	if s == nil { return }
	delete(s.entries)
	if s.arena_ready { mem.dynamic_arena_destroy(&s.arena) }
	s^ = {}
}

sink_clear :: proc(s: ^Sink) {
	if s == nil { return }
	clear(&s.entries)
	if s.arena_ready { mem.dynamic_arena_reset(&s.arena) }
	s.oom = false
}

@(private)
sink_ensure :: proc(s: ^Sink, fallback: runtime.Allocator) -> runtime.Allocator {
	if s.allocator.procedure == nil {
		s.allocator = fallback
		s.entries.allocator = fallback
	}
	if !s.arena_ready {
		mem.dynamic_arena_init(&s.arena, s.allocator, s.allocator)
		s.arena_ready = true
	}
	return mem.dynamic_arena_allocator(&s.arena)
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
clone_steps :: proc(steps: []tape.Step, allocator: runtime.Allocator) -> ([]tape.Step, runtime.Allocator_Error) {
	if len(steps) == 0 { return nil, nil }
	out, err := make([]tape.Step, len(steps), allocator)
	if err != nil { return nil, err }
	for s, i in steps {
		#partial switch v in s {
		case tape.Name:
			cloned, cerr := strings.clone(string(v), allocator)
			if cerr != nil { return nil, cerr }
			out[i] = tape.Name(cloned)
		case tape.Index:
			out[i] = v
		}
	}
	return out, nil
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
	case .Not_A_Member:      return "const" if l != nil && l.constant else "enum"
	case .Missing_Field:     return "required"
	case .No_Arm:            return "anyOf"
	case .Many_Arms:         return "oneOf"
	case .Duplicate_Key:     return "duplicateKey"
	}
	return ""
}

@(private)
order_entries :: proc(sink: ^Sink, from: int) {
	if sink == nil || len(sink.entries) - from <= 1 { return }
	slice.stable_sort_by(sink.entries[from:], proc(a, b: Check_Error) -> bool {
		if a.at != b.at { return a.at < b.at }
		if c := strings.compare(a.instance_location, b.instance_location); c != 0 { return c < 0 }
		if c := strings.compare(a.keyword_location, b.keyword_location); c != 0 { return c < 0 }
		if a.kind != b.kind { return a.kind < b.kind }
		return strings.compare(a.expected, b.expected) < 0
	})
}
