package query

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/regex"

// Regular expressions over a value's text, by dialect: a pattern compiled once and kept for the run, its matches as
// byte bounds, and the walk from bytes to code points. The language picks the dialect and the flags and shapes what
// a match reports.

Regex :: regex.Regex
Regex_Dialect :: regex.Syntax
Regex_Flags :: regex.Flags

@(private)
REGEX_CACHED :: 64 // the patterns `regex_cache_trim` keeps, past which it starts the cache over

@(private)
Cached_Regex :: struct {
	pattern:   string, // in the cache's arena
	dialect:   Regex_Dialect,
	flags:     Regex_Flags,
	automaton: bool,
	spans:     bool,
	re:        ^Regex, // in the cache's arena, nil for a pattern that did not compile
	failure:   string, // the matcher's message for such a pattern, in the cache's arena
}

// The patterns a run compiled, the ones that did not compile among them, and the matcher's working memory, which live
// until `regex_cache_destroy`. A pattern is valid until `regex_cache_trim`, which a caller calls only when none is in
// use. A zero cache is empty.
Regex_Cache :: struct {
	arena:   mem.Dynamic_Arena,
	ready:   bool,
	entries: [dynamic]Cached_Regex,
	scratch: regex.Scratch,
	message: [dynamic]u8, // the last pattern error's text, which an error's `detail` borrows
}

@(private = "file")
regex_cache_get :: proc(
	c: ^Regex_Cache, alloc: runtime.Allocator, text: string,
	dialect: Regex_Dialect, flags: Regex_Flags, automaton, spans: bool,
) -> (entry: ^Cached_Regex, oom: bool) {
	for &e in c.entries {
		if e.pattern == text && e.dialect == dialect && e.flags == flags && e.automaton == automaton && e.spans == spans {
			return &e, false
		}
	}
	if !c.ready {
		mem.dynamic_arena_init(&c.arena, alloc, alloc, block_size = 16 << 10, out_band_size = 4 << 10)
		c.entries = make([dynamic]Cached_Regex, alloc)
		c.ready = true
	}
	arena := mem.dynamic_arena_allocator(&c.arena)
	compiled, err := regex.compile(text, dialect, flags, arena, alloc, automaton = automaton, spans = spans)
	if err.kind == .Memory {
		return nil, true
	}
	e := Cached_Regex{dialect = dialect, flags = flags, automaton = automaton, spans = spans}
	kept: runtime.Allocator_Error
	e.pattern, kept = strings.clone(text, arena)
	if kept == nil {
		if err.kind == .None {
			e.re, kept = new_clone(compiled, arena)
		} else {
			e.failure, kept = strings.clone(err.message, arena)
		}
	}
	if kept != nil {
		return nil, true
	}
	if _, app_err := append(&c.entries, e); app_err != nil {
		return nil, true
	}
	return &c.entries[len(c.entries) - 1], false
}

// The compiled `pattern` under `dialect` and `flags`, from the cache or compiled now. A pattern that does not compile
// fails with `.Pattern`, `.Match`, `a` the pattern and `detail` the matcher's message, which lives until the cache's
// next failure. The failure is cached as the pattern is.
regex_compile :: proc(h: ^Heap, c: ^Regex_Cache, pattern: Value, dialect: Regex_Dialect, flags: Regex_Flags, automaton := false, spans := true) -> (re: ^Regex, status: Status) {
	entry, oom := regex_cache_get(c, heap_allocator(h), text_of(pattern), dialect, flags, automaton, spans)
	if oom {
		return nil, fail_memory(h)
	}
	if entry.re == nil {
		return nil, regex_failed_with(h, c, entry.failure, pattern)
	}
	return entry.re, .Ok
}

// Matches `text` against `pattern` using `c` backed by `backing` (no `Heap`), returning `fail_open` on compile/scratch/search error.
@(require_results)
regex_cache_matches :: proc(c: ^Regex_Cache, backing: runtime.Allocator, pattern, text: string, dialect := Regex_Dialect.Ecma, steps := regex.STEP_LIMIT, fail_open := false) -> bool {
	entry, oom := regex_cache_get(c, backing, pattern, dialect, {}, automaton = false, spans = true)
	if oom || entry.re == nil {
		return fail_open
	}
	if c.scratch.held.gate == nil {
		scratch, err := regex.scratch_make(backing)
		if err.kind != .None {
			return fail_open
		}
		c.scratch = scratch
	}
	matched, err := regex.search(entry.re, text, 0, nil, &c.scratch, steps)
	return fail_open if err.kind != .None else matched
}

// Starts the cache over once it holds `REGEX_CACHED` patterns, which makes every pattern it gave out invalid.
regex_cache_trim :: proc(c: ^Regex_Cache) {
	if len(c.entries) >= REGEX_CACHED {
		clear(&c.entries)
		mem.dynamic_arena_reset(&c.arena)
	}
}

@(private)
regex_failed_with :: proc(h: ^Heap, c: ^Regex_Cache, message: string, pattern := ABSENT) -> Status {
	clear(&c.message)
	c.message.allocator = heap_allocator(h)
	if _, app_err := append(&c.message, message); app_err != nil {
		return fail_memory(h)
	}
	return fail(h, .Pattern, .Match, pattern, detail = string(c.message[:]))
}

// The first match of `re` in `s` at or after byte `at`, its bounds in `found`: two byte positions per group, the
// whole match first, -1 for a group that took no part. `found` holds two ints for at most each group, or none to ask
// only whether there is a match. When `steps > 0`, the search stops with `.Budget` (`.Steps`) after that many steps;
// otherwise a search that gives up fails with `.Pattern` and the matcher's message.
regex_search :: proc(h: ^Heap, c: ^Regex_Cache, re: ^Regex, s: string, at: int, found: []int, steps: u64 = 0) -> (hit: bool, status: Status) {
	if c.scratch.held.gate == nil {
		scratch, err := regex.scratch_make(heap_allocator(h))
		if err.kind != .None {
			return false, fail_memory(h)
		}
		c.scratch = scratch
	}
	err: regex.Error
	hit, err = regex.search(re, s, at, found, &c.scratch, steps)
	if err.kind != .None {
		if err.kind == .Steps && steps > 0 {
			_ = fail(h, .Budget, .Match)
			h.err.budget = .Steps
			return false, .Error
		}
		if err.kind == .Memory {
			return false, fail_memory(h)
		}
		return false, regex_failed_with(h, c, err.message)
	}
	return hit, .Ok
}

// Compiles `pattern` under Oniguruma syntax into an immutable owned `^regex.Regex` allocated from
// `allocator` (with both its DFA and span automata built), independent of a per-worker `Regex_Cache`.
@(require_results)
regex_compile_owned :: proc(pattern: string, flags: regex.Flags, allocator: runtime.Allocator) -> (re: ^regex.Regex, err: regex.Error) {
	if allocator.procedure == nil {
		return nil, {.Memory, "out of memory"}
	}
	allocated: runtime.Allocator_Error
	re, allocated = new(regex.Regex, allocator)
	if allocated != nil || re == nil {
		return nil, {.Memory, "out of memory"}
	}
	compiled: regex.Regex
	compiled, err = regex.compile(pattern, .Oniguruma, flags, allocator, allocator, automaton = true, spans = true)
	if err.kind != .None {
		free(re, allocator)
		return nil, err
	}
	re^ = compiled
	return re, err
}

// Searches `re` from `start` against `steps`, deducting the work the base engine took. Returns the
// match, whether the engine's own per-start retry cap fired rather than the caller's step budget, and
// `.Error` for caller budget exhaustion, cancellation, engine memory failure, or the retry cap.
@(require_results)
regex_search_bounded :: proc(
	re: ^regex.Regex,
	sc: ^regex.Scratch,
	text: string,
	start: int,
	captures: []int,
	steps: ^Step_Budget,
) -> (found: bool, retry_exceeded: bool, status: Status) {
	if re == nil || sc == nil || sc.held.gate == nil {
		return false, false, .Error
	}
	if steps != nil && steps.cancel != nil && intrinsics.atomic_load_explicit(steps.cancel, .Relaxed) != 0 {
		return false, false, .Error
	}
	limit: u64 = 0
	limited := false
	if steps != nil {
		rem, bounded := step_budget_remaining(steps)
		if bounded {
			if rem == 0 {
				return false, false, .Error
			}
			limit, limited = rem, true
		}
	}
	err: regex.Error
	found, err = regex.search(re, text, start, captures, sc, limit)
	if limited {
		step_budget_spend(steps, sc.spent)
	}
	if steps != nil && steps.cancel != nil && intrinsics.atomic_load_explicit(steps.cancel, .Relaxed) != 0 {
		return false, false, .Error
	}
	if err.kind == .None {
		return found, false, .Ok
	}
	if err.kind == .Steps {
		// With a caller bound, work below it means the engine's per-start retry cap fired.
		if limited && sc.spent >= limit {
			return false, false, .Error
		}
		return false, true, .Error
	}
	return false, false, .Error
}

// Chooses the first participating group of `name` (for duplicate Oniguruma names), or the
// first group with that name when none participated; returns -1 if unknown.
regex_find_capture_group :: proc "contextless" (names: []string, name: string, found: []int) -> int {
	fallback := -1
	for i in 1 ..< len(names) {
		if names[i] != name {
			continue
		}
		if fallback < 0 {
			fallback = i
		}
		if 2 * i + 1 < len(found) && found[2 * i] >= 0 {
			return i
		}
	}
	return fallback
}

@(private = "file")
append_text :: #force_inline proc(out: ^[dynamic]u8, s: string) -> bool {
	if len(s) == 0 {
		return true
	}
	_, err := append(out, ..transmute([]u8)s)
	return err == nil
}

// Expands a `$1` / `${1}` / `${name}` / `$$` replacement template for a regex match into `out`.
@(private)
regex_expand_template :: proc(
	h: ^Heap,
	out: ^[dynamic]u8,
	repl, subject: string,
	names: []string,
	found: []int,
	validate_only := false,
) -> Status {
	i := 0
	for i < len(repl) {
		if repl[i] != '$' {
			start := i
			for i < len(repl) && repl[i] != '$' {
				i += 1
			}
			if !validate_only && !append_text(out, repl[start:i]) {
				return fail_memory(h)
			}
			continue
		}
		if i + 1 >= len(repl) {
			if !validate_only && !append_text(out, "$") {
				return fail_memory(h)
			}
			break
		}
		c := repl[i + 1]
		if c == '$' {
			if !validate_only && !append_text(out, "$") {
				return fail_memory(h)
			}
			i += 2
			continue
		}
		if c == '{' {
			j := i + 2
			for j < len(repl) && repl[j] != '}' {
				j += 1
			}
			if j >= len(repl) {
				return raise_text(h, "regex_replace: unclosed ${...} group")
			}
			gname := repl[i + 2:j]
			g := -1
			all_digits := len(gname) > 0
			for b in transmute([]u8)gname {
				if b < '0' || b > '9' {
					all_digits = false
					break
				}
			}
			if all_digits {
				idx := 0
				overflow := false
				for b in transmute([]u8)gname {
					if idx > (max(int) - 9) / 10 {
						overflow = true
						break
					}
					idx = idx * 10 + int(b - '0')
				}
				if overflow || idx >= len(names) {
					return raise_text(h, "regex_replace: unknown numeric capture group")
				}
				g = idx
			} else {
				g = regex_find_capture_group(names, gname, found)
				if g < 0 {
					return raise_text(h, "regex_replace: unknown capture group '", gname, "'")
				}
			}
			if !validate_only && 2 * g + 1 < len(found) && found[2 * g] >= 0 {
				if !append_text(out, subject[found[2 * g]:found[2 * g + 1]]) {
					return fail_memory(h)
				}
			}
			i = j + 1
			continue
		}
		if c >= '0' && c <= '9' {
			j := i + 1
			idx := 0
			digits := 0
			for j < len(repl) && repl[j] >= '0' && repl[j] <= '9' && digits < 2 {
				idx = idx * 10 + int(repl[j] - '0')
				j += 1
				digits += 1
			}
			if idx >= len(names) {
				return raise_text(h, "regex_replace: unknown numeric capture group")
			}
			if !validate_only && 2 * idx + 1 < len(found) && found[2 * idx] >= 0 {
				if !append_text(out, subject[found[2 * idx]:found[2 * idx + 1]]) {
					return fail_memory(h)
				}
			}
			i = j
			continue
		}
		return raise_text(h, "regex_replace: invalid replacement escape")
	}
	return .Ok
}

// Replaces the first match (or all non-overlapping matches when `all` is true) of `re` in `subject`
// using `$1` / `${1}` / `${name}` / `$$` template expansion. When no match occurred, returns `matched = false`
// with `res = ABSENT` (zero string allocation). If `sc` is nil, allocates temporary scratch from `h`.
// When `search_fn` is non-nil, it is called for each search instead of `regex_search_bounded`.
@(require_results)
regex_replace_template :: proc(
	h: ^Heap,
	re: ^Regex,
	sc: ^regex.Scratch,
	subject, repl: string,
	all: bool,
	steps: ^Step_Budget = nil,
	search_fn: proc(user: rawptr, re: ^Regex, s: string, at: int, found: []int) -> (bool, Status) = nil,
	user: rawptr = nil,
) -> (res: Value, matched: bool, status: Status) {
	if strings.index_byte(repl, '$') >= 0 {
		regex_expand_template(h, nil, repl, "", re.names, nil, validate_only = true) or_return
	}
	alloc := heap_allocator(h)
	local_sc: regex.Scratch
	use_sc := sc
	if search_fn == nil && (use_sc == nil || use_sc.held.gate == nil) {
		s, serr := regex.scratch_make(alloc)
		if serr.kind != .None {
			return NULL, false, fail_memory(h)
		}
		local_sc = s
		use_sc = &local_sc
	}
	defer if local_sc.held.gate != nil {
		regex.scratch_destroy(&local_sc)
	}

	found_stack: [64]int
	need_found := max(len(re.names), 1) * 2
	found := found_stack[:need_found] if need_found <= len(found_stack) else nil
	found_heap: []int
	if found == nil {
		ferr: runtime.Allocator_Error
		found_heap, ferr = make([]int, need_found, alloc)
		if ferr != nil {
			return NULL, false, fail_memory(h)
		}
		found = found_heap
	}
	defer if found_heap != nil {
		delete(found_heap, alloc)
	}

	out: [dynamic]u8
	defer delete(out)

	cursor := 0
	at := 0
	for at <= len(subject) {
		step_budget_charge(h, steps, .Match) or_return
		hit: bool
		if search_fn != nil {
			hst: Status
			hit, hst = search_fn(user, re, subject, at, found)
			if hst != .Ok {
				return NULL, false, hst
			}
		} else {
			retry: bool
			hst: Status
			hit, retry, hst = regex_search_bounded(re, use_sc, subject, at, found, steps)
			if hst != .Ok {
				if h.err.kind != .None {
					return NULL, false, .Error
				}
				if retry {
					return NULL, false, raise_text(h, "regular expression match exceeded the retry limit")
				}
				_ = fail(h, .Budget, .Match)
				h.err.budget = .Steps
				return NULL, false, .Error
			}
		}
		if !hit {
			break
		}
		lo, hi := found[0], found[1]
		if lo < cursor {
			break
		}
		if !matched {
			out.allocator = alloc
			if reserve(&out, len(subject) + 16) != nil {
				return NULL, false, fail_memory(h)
			}
			matched = true
		}
		if !append_text(&out, subject[cursor:lo]) {
			return NULL, false, fail_memory(h)
		}
		regex_expand_template(h, &out, repl, subject, re.names, found) or_return
		cursor = hi
		if !all {
			break
		}
		if hi == lo {
			if hi < len(subject) {
				_, rw := utf8.decode_rune_in_string(subject[hi:])
				if rw <= 0 {
					rw = 1
				}
				if !append_text(&out, subject[hi:hi + rw]) {
					return NULL, false, fail_memory(h)
				}
				cursor = hi + rw
				at = cursor
			} else {
				break
			}
		} else {
			at = hi
		}
	}
	if !matched {
		return ABSENT, false, .Ok
	}
	if !append_text(&out, subject[cursor:]) {
		return NULL, false, fail_memory(h)
	}
	res = text_value(h, string(out[:])) or_return
	return res, true, .Ok
}

@(private = "file")
glob_literal :: proc(b: ^strings.Builder, c: u8) -> bool {
	switch c {
	case '.', '^', '$', '*', '+', '?', '(', ')', '[', ']', '{', '}', '|', '\\':
		if _, err := strings.write_byte(b, '\\'); err != nil { return false }
	}
	_, err := strings.write_byte(b, c)
	return err == nil
}

@(private = "file")
glob_class_char :: proc(b: ^strings.Builder, r: rune) -> bool {
	switch r {
	case '\\', ']', '[', '^', '-':
		if _, err := strings.write_byte(b, '\\'); err != nil { return false }
	}
	_, err := strings.write_rune(b, r)
	return err == nil
}

@(private = "file")
glob_class_atom :: proc(g: string, at: ^int) -> (rune, bool) {
	if at^ >= len(g) { return 0, false }
	if g[at^] == '\\' {
		if at^ + 1 >= len(g) { return 0, false }
		r, w := utf8.decode_rune_in_string(g[at^ + 1:])
		if w <= 0 || (r == utf8.RUNE_ERROR && w == 1) { return 0, false }
		at^ += 1 + w
		return r, true
	}
	if g[at^] == ']' { return 0, false }
	r, w := utf8.decode_rune_in_string(g[at^:])
	if w <= 0 || (r == utf8.RUNE_ERROR && w == 1) { return 0, false }
	at^ += w
	return r, true
}

@(private = "file")
glob_emit_class :: proc(b: ^strings.Builder, g: string, at: ^int) -> bool {
	n, i := len(g), at^ + 1
	if i >= n { return false }
	if _, err := strings.write_byte(b, '['); err != nil { return false }
	if g[i] == '!' || g[i] == '^' {
		i += 1
		if _, err := strings.write_byte(b, '^'); err != nil { return false }
	}
	if i >= n { return false }
	first, count := true, 0
	for i < n {
		c: rune
		cok: bool
		if g[i] == ']' {
			if !first { break }
			c, cok = ']', true
			i += 1
		} else {
			c, cok = glob_class_atom(g, &i)
		}
		if !cok { return false }
		if i < n && g[i] == '-' {
			if i + 1 < n && g[i + 1] != ']' {
				j := i + 1
				e, eok := glob_class_atom(g, &j)
				if !eok || c > e { return false }
				if !glob_class_char(b, c) { return false }
				if _, err := strings.write_byte(b, '-'); err != nil { return false }
				if !glob_class_char(b, e) { return false }
				i = j
				first, count = false, count + 1
				continue
			}
			if !glob_class_char(b, c) || !glob_class_char(b, '-') { return false }
			i += 1
			first, count = false, count + 1
			continue
		}
		if !glob_class_char(b, c) { return false }
		first, count = false, count + 1
	}
	if count == 0 || i >= n || g[i] != ']' {
		return false
	}
	if _, err := strings.write_byte(b, ']'); err != nil { return false }
	at^ = i + 1
	return true
}

@(private)
MAX_GLOB_BRACE_DEPTH :: 64

@(private = "file")
glob_emit_until :: proc(b: ^strings.Builder, g: string, at: ^int, in_brace: bool, depth: int) -> bool {
	for at^ < len(g) {
		c := g[at^]
		switch c {
		case '{':
			if depth >= MAX_GLOB_BRACE_DEPTH { return false }
			at^ += 1
			if _, err := strings.write_string(b, "(?:"); err != nil { return false }
			if !glob_emit_brace(b, g, at, depth + 1) { return false }
			if _, err := strings.write_byte(b, ')'); err != nil { return false }
		case '}':
			if in_brace { return true }
			return false
		case ',':
			if in_brace { return true }
			fallthrough
		case:
			at^ += 1
			if !glob_literal(b, c) { return false }
		case '*':
			at^ += 1
			if _, err := strings.write_string(b, ".*"); err != nil { return false }
		case '?':
			at^ += 1
			if _, err := strings.write_byte(b, '.'); err != nil { return false }
		case '[':
			if !glob_emit_class(b, g, at) { return false }
		case '\\':
			at^ += 1
			if at^ >= len(g) { return false }
			if !glob_literal(b, g[at^]) { return false }
			at^ += 1
		}
	}
	return true
}

@(private = "file")
glob_emit_brace :: proc(b: ^strings.Builder, g: string, at: ^int, depth: int) -> bool {
	for {
		if !glob_emit_until(b, g, at, true, depth) || at^ >= len(g) { return false }
		if g[at^] == '}' {
			at^ += 1
			return true
		}
		if g[at^] == ',' {
			at^ += 1
			if _, err := strings.write_byte(b, '|'); err != nil { return false }
			continue
		}
		return false
	}
}

// Translates glob syntax (`*`, `?`, `[...]` classes with `!`/`^` negation, nested `{a,b}`
// alternation, and `\` escapes) into an anchored dot-all Oniguruma pattern `\A(?s:...)\z`
// allocated from `allocator`. Malformed classes and unbalanced braces return `ok = false`.
@(require_results)
glob_to_regex :: proc(glob: string, allocator: runtime.Allocator) -> (pattern: string, ok: bool) {
	if allocator.procedure == nil || len(glob) > (max(int) - 32) / 3 {
		return "", false
	}
	sb, berr := strings.builder_make_len_cap(0, len(glob) * 3 + 32, allocator)
	if berr != nil {
		return "", false
	}
	success := false
	defer if !success { strings.builder_destroy(&sb) }
	if _, err := strings.write_string(&sb, `\A(?s:`); err != nil { return "", false }
	at := 0
	if !glob_emit_until(&sb, glob, &at, false, 0) || at != len(glob) { return "", false }
	if _, err := strings.write_string(&sb, `)\z`); err != nil { return "", false }
	success = true
	return strings.to_string(sb), true
}

regex_cache_destroy :: proc(c: ^Regex_Cache) {
	if c.ready {
		delete(c.entries)
		mem.dynamic_arena_destroy(&c.arena)
	}
	delete(c.message)
	regex.scratch_destroy(&c.scratch)
	c^ = {}
}

// A walk along a text a code point at a time that turns byte positions into code point indexes and back. It moves from
// where it was last asked, so positions asked in order cost one walk of the text.
Code_Walk :: struct {
	pos, n: int, // n code points start before byte pos
}

// The code points that start before byte `pos`.
code_points_before :: proc "contextless" (w: ^Code_Walk, s: string, pos: int) -> int {
	for i in pos ..< w.pos {
		w.n -= int(s[i] & 0xC0 != 0x80)
	}
	for i in w.pos ..< pos {
		w.n += int(s[i] & 0xC0 != 0x80)
	}
	w.pos = pos
	return w.n
}
