package build_test

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"
import mt "stury:testkit/mock_tape"
import mw "stury:testkit/mock_walk"

// Format-free mock format descriptors, a tiny JSON-like token walker (with optional fact syntax), and test helpers.
//
// Mock grammar:
//   value   := facts? (object | array | string | number | "true" | "false" | "null") inline_fact?
//   object  := "{" (member ("," member)*)? facts? "}"
//   member  := facts? string ":" value
//   array   := "[" (value ("," value)*)? facts? "]"
//   string  := '"' ... '"' | "'" ... "'" (a single-quoted text's spelling holds `.Single`, for a `.Styles` document)
//   facts   := ("/*" ... "*/" -> .Comment | "@" ident -> .Tag | "&" ident -> .Anchor | "%" ident -> .Directive | "!" ident "!" -> .Comment_Foot
//               | "*" ident -> .Alias | "?" ident -> .Instruction | "$" ident -> .Doctype | "|" ident "|" -> .Instruction_Foot
//               | "#" digits -> .Tag_Number | "~" ident "=\"" ... "\"" -> .Attribute | "^" ident -> .Namespace)
//   An attribute's value decodes when it holds `\`, carries the first format mark when it holds `^`, and its name
//   decodes when it holds an upper case letter. A namespace is `html`, `svg` or `math`.
//   inline  := "//" [^\n]* -> .Comment_Inline

@(rodata)
MOCK_RULES := tape.Rules {
	format  = "mock",
	details = {
		{},
		{"bad_syntax", "Bad mock syntax"},
	},
}

mock_bounds    :: mt.bounds
mock_same_text :: mt.same_text_raw
mock_key_hash  :: mt.key_hash_raw
mock_room      :: mt.room_raw
mock_decode    :: mt.decode_raw
mock_bound     :: mt.bound

// A number's decimal digits, or a tag number's past its `#`.
mock_number :: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number {
	lo := t.lo + 1 if t.role == .Tag_Number else t.lo
	v: u64
	for b in src[lo:t.lo + u64(t.n)] {
		v = v * 10 + u64(b - '0')
	}
	return {bits = v, kind = .Uint if v > u64(max(i64)) else .Int}
}

@(rodata)
MOCK_FMT := tape.Format {
	name      = "mock",
	id        = tape.Format_Id(100),
	facts     = {.Comment, .Comment_Inline, .Comment_Foot, .Tag, .Tag_Number, .Anchor, .Directive},
	caps      = {.Rewalk},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	number    = mock_number,
	room      = mock_room,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

@(rodata)
MOCK_NO_REWALK_FMT := tape.Format {
	name      = "mock_no_rewalk",
	id        = tape.Format_Id(101),
	facts     = {.Comment, .Comment_Inline, .Comment_Foot, .Tag, .Anchor, .Directive},
	caps      = {},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

@(rodata)
MOCK_NAMES_AHEAD_FMT := tape.Format {
	name      = "mock_names_ahead",
	id        = tape.Format_Id(102),
	facts     = {.Comment},
	caps      = {.Names_Ahead},
	dups      = .Last,
	bounds    = mock_bounds,
	decode    = mock_decode,
	room      = mock_room,
	same_text = mock_same_text,
	key_hash  = mock_key_hash,
}

mock_respell :: proc "contextless" (src: []u8, lo, hi: u64) -> u16 {
	_ = src
	return u16(min(hi - lo, 15)) | 0x0100
}

// Extract raw source text of a node (or span answer).
node_text_raw :: proc(doc: ^tape.Document, idx: tape.Node_Index) -> string {
	n := doc.nodes[idx]
	return string(doc.src[n.lo:][:n.n])
}

span_text_raw :: proc(src: []u8, a: tape.Span_Answer) -> string {
	return string(src[a.lo:a.hi])
}

mock_is_ident :: proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
}

mock_run_whole :: proc "contextless" (
	src: []u8,
	opts: tape.Options,
	h: ^$H,
	regs: ^hook.Regs,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
) -> (u64, tape.Error, bool) {
	at, err, _ := mw.walk(src, opts, &MOCK_RULES, mw.BUILD_FACTS, h, regs, on)
	return at, err, false
}

mock_walk_validate :: proc "contextless" (src: []u8, opts: tape.Options, h: ^hook.No_Hooks, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
	_, _ = allocator, ctx
	return mock_run_whole(src, opts, h, regs, hook.no_hook)
}

mock_walk_build :: proc "contextless" (src: []u8, opts: tape.Options, h: ^build.Builder, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
	_, _ = allocator, ctx
	return mock_run_whole(src, opts, h, regs, build.builder_hook)
}

mock_walk_build_facts :: proc "contextless" (src: []u8, opts: tape.Options, h: ^build.Builder, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
	_, _ = allocator, ctx
	return mock_run_whole(src, opts, h, regs, build.builder_hook_facts)
}

mock_walk_scan :: proc "contextless" (src: []u8, opts: tape.Options, h: ^build.Scanner, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
	_, _ = allocator, ctx
	return mock_run_whole(src, opts, h, regs, build.scanner_hook)
}

mock_walk_find :: proc "contextless" (src: []u8, opts: tape.Options, h: ^build.Finder, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
	_, _ = allocator, ctx
	return mock_run_whole(src, opts, h, regs, build.finder_hook)
}

mock_scan_rewalk :: proc "contextless" (h: ^build.Scanner, regs: ^hook.Regs, lo: u64) -> hook.Walk_Result {
	return mw.rewalk(h.b.doc.src, lo, mw.BUILD_FACTS, h, regs, build.scanner_hook)
}

mock_find_rewalk :: proc "contextless" (h: ^build.Finder, lo: u64) -> hook.Walk_Result {
	regs: hook.Regs
	return mw.rewalk(h.src, lo, mw.BUILD_FACTS, h, &regs, build.finder_hook)
}

mock_build_doc :: proc(text: string, opts := tape.Options{}, facts := false, allocator := context.allocator) -> (tape.Document, tape.Error) {
	src := transmute([]u8)text
	if facts {
		return build.read_build(src, &MOCK_FMT, &MOCK_RULES, opts, allocator, mock_bound, mock_walk_build_facts, build.builder_finish_dups, reserve = false)
	}
	return build.read_build(src, &MOCK_FMT, &MOCK_RULES, opts, allocator, mock_bound, mock_walk_build, build.builder_finish_dups, reserve = false)
}
