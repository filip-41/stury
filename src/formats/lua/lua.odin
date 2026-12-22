package lua

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import ops_build "stury:lib/ops/build"

// Data-only Lua 5.4 configuration subset codec.
// Supports `return <expr> [;]` or bare `<ident> = <expr> [;]` assignments, tables,
// strings (single/double/long-bracket with all Lua 5.4 escapes), decimal & hex numbers,
// `nil`/`true`/`false`, `--` line comments, `--[=[...]=]` block comments, and optional line-1 `#!` shebang.
// Cleanly refuses code constructs (`local`, `function`, calls, control flow, binary ops, refs, metatables).

Spec :: enum u8 {
	Lua,
}

Options :: tape.Options

ID :: tape.FORMAT_ID_LUA
@(private)
CAPS :: tape.Caps{.Names_Ahead, .Json_Numbers, .Preserve_Float}
@(private)
FACTS :: tape.COMMENTS + {.Style}

@(private, rodata)
FORMATS := [Spec]tape.Format{
	.Lua = {
		name      = "lua",
		id        = ID,
		facts     = FACTS,
		caps      = CAPS,
		dups      = .Last,
		bounds    = bounds,
		decode    = text_decoded,
		number    = lua_number,
		same_text = same_text,
		key_hash  = key_hash,
		room      = decode_room,
		close_end = close_end,
	},
}

// Returns the static `tape.Format` handle for `spec`, or nil if out of range.
as :: proc "contextless" (spec := Spec.Lua) -> ^tape.Format {
	return &FORMATS[spec] if spec <= max(Spec) else nil
}

// Returns the runtime `tape.Reads` dispatch table for `spec`, or nil if out of range.
reads :: proc "contextless" (spec := Spec.Lua) -> ^tape.Reads {
	return tape.format_reads(Spec, ID, validate, build, scan, Records, records_open, records_validate, records_next, records_scan) if spec <= max(Spec) else nil
}

// Writes the message of `err` for `src` into `buf` and returns it, led by its line and column.
error_message :: proc "contextless" (buf: []u8, err: tape.Error, src: []u8) -> string {
	return tape.error_message(buf, err, src, as(.Lua))
}

@(private)
read_refused :: #force_inline proc "contextless" (spec: Spec, opts: Options) -> tape.Error {
	if spec > max(Spec) {
		return tape.Bad_Option{"spec"}
	}
	if opts.pieces != nil {
		return tape.Bad_Option{"pieces"}
	}
	return nil
}

// Validates `src` as data-only Lua 5.4 config.
@(require_results)
validate :: #force_inline proc(src: []u8, spec := Spec.Lua, opts := Options{}, allocator := context.allocator) -> tape.Error {
	if e := read_refused(spec, opts); e != nil {
		return e
	}
	return validate_as(src, true, opts, allocator) if tape.read_lax(opts) else validate_as(src, false, opts, allocator)
}

// Builds a `tape.Document` from data-only Lua 5.4 config `src`.
@(require_results)
build :: #force_inline proc(src: []u8, spec := Spec.Lua, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	if e := read_refused(spec, opts); e != nil {
		return {}, e
	}
	if tape.read_lax(opts) {
		return build_as(src, true, opts, allocator)
	}
	return build_as(src, false, opts, allocator)
}

// Scans data-only Lua 5.4 config `src`, retaining only nodes reached by `demand`.
@(require_results)
scan :: #force_inline proc(src: []u8, demand: ^tape.Demand, spec := Spec.Lua, read := tape.Read_Options{}, opts := Options{}, allocator := context.allocator) -> (tape.Document, tape.Error) {
	if e := read_refused(spec, opts); e != nil {
		return {}, e
	}
	if tape.read_lax(opts) {
		return scan_as(src, demand, true, read, opts, allocator)
	}
	return scan_as(src, demand, false, read, opts, allocator)
}

@(private = "file")
validate_as :: #force_no_inline proc(src: []u8, $LAX: bool, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, LAX, opts, h, regs, a, ctx, hook.no_hook)
	}
	return ops_build.read_validate(src, &FORMATS[.Lua], opts, allocator, -1, walk_fn)
}

@(private = "file")
build_as :: #force_no_inline proc(src: []u8, $LAX: bool, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Builder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, LAX, opts, h, regs, a, ctx, ops_build.builder_hook_facts)
	}
	doc, err := ops_build.read_build(src, &FORMATS[.Lua], &RULES, opts, caller, node_bound, walk_fn, ops_build.builder_finish_dups, max(int))
	return ops_build.spelled_present(doc, err)
}

@(private = "file")
scan_as :: #force_no_inline proc(src: []u8, demand: ^tape.Demand, $LAX: bool, read: tape.Read_Options, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	walk_fn :: #force_inline proc "contextless" (src: []u8, opts: Options, h: ^ops_build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return walk_text(src, LAX, opts, h, regs, a, ctx, ops_build.scanner_key_skip_hook)
	}
	doc, err := ops_build.read_scan(src, demand, &FORMATS[.Lua], read, opts, caller, nil, node_bound, walk_fn)
	return ops_build.spelled_present(doc, err)
}

@(private)
node_bound :: #force_inline proc "contextless" (src: []u8, _: u64) -> u64 {
	return u64(len(src)) + 8
}

@(private = "file")
scan_balanced_table_end :: proc "contextless" (src: []u8, lo: u64) -> (u64, bool) #no_bounds_check {
	n := len(src)
	if lo >= u64(n) || src[lo] != '{' {
		return 0, false
	}
	depth := 1
	p := int(lo) + 1
	for p < n {
		b := src[p]
		if b == '{' {
			depth += 1
			p += 1
			continue
		}
		if b == '}' {
			depth -= 1
			p += 1
			if depth == 0 {
				return u64(p), true
			}
			continue
		}
		if b == '\'' || b == '"' {
			q := b
			p += 1
			for p < n {
				if src[p] == '\\' {
					p += 2 if p + 1 < n else 1
					continue
				}
				if src[p] == q {
					p += 1
					break
				}
				p += 1
			}
			continue
		}
		if b == '-' && p + 1 < n && src[p + 1] == '-' {
			p += 2
			if eq, olen, is_long := match_long_open(src, p); is_long {
				p += olen
				for p < n {
					if src[p] == ']' && p + eq + 1 < n {
						ok := true
						for k in 0 ..< eq {
							if src[p + 1 + k] != '=' { ok = false; break }
						}
						if ok && src[p + eq + 1] == ']' {
							p += eq + 2
							break
						}
					}
					p += 1
				}
				continue
			}
			for p < n && src[p] != '\n' && src[p] != '\r' {
				p += 1
			}
			continue
		}
		if b == '[' {
			if eq, olen, is_long := match_long_open(src, p); is_long {
				p += olen
				for p < n {
					if src[p] == ']' && p + eq + 1 < n {
						ok := true
						for k in 0 ..< eq {
							if src[p + 1 + k] != '=' { ok = false; break }
						}
						if ok && src[p + eq + 1] == ']' {
							p += eq + 2
							break
						}
					}
					p += 1
				}
				continue
			}
		}
		p += 1
	}
	return 0, false
}

// Closing byte offset just past container `at` (e.g. past `}`), or false when unavailable.
@(private)
close_end :: proc "contextless" (doc: ^tape.Document, at: tape.Node_Index) -> (u64, bool) {
	if doc == nil || uint(at) >= uint(len(doc.nodes)) {
		return 0, false
	}
	nd := doc.nodes[at]
	if at == tape.ROOT {
		if len(doc.nodes) == 0 || (doc.root_close == 0 && (len(doc.src) > 0 || doc.flags & {.Cut, .Stopped} != {})) || doc.root_close > u64(len(doc.src)) {
			return 0, false
		}
		if nd.kind >= .Array && nd.lo < u64(len(doc.src)) && doc.src[nd.lo] == '{' {
			if end, ok := scan_balanced_table_end(doc.src, nd.lo); ok {
				return end, true
			}
		}
		return doc.root_close, true
	}
	if nd.kind < .Array || .Held in doc.flags || doc.flags & {.Cut, .Stopped} != {} {
		return 0, false
	}
	return scan_balanced_table_end(doc.src, nd.lo)
}
