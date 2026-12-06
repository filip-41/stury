package jsonpath

import "base:runtime"
import "core:mem"
import "stury:lib/base/regex"
import "stury:lib/core/tape"
import "stury:lib/query"

// Package jsonpath implements RFC 9535 JSONPath over `stury:lib/query`:
// - `ast.odin`: immutable compiled `Program`, AST nodes, error types, and arena ownership.
// - `parse.odin`: `compile`, explicit-stack parser frame machine, and query/bracket segment parsing.
// - `parse_expr.odin`: filter expression parsing and RFC 9535 §2.4 well-typedness checking.
// - `lex.odin`: strict RFC 9535 lexical helpers for literals, strings, numbers, and indices.
// - `plan.odin`: `query.Plan` demand analysis and `static_paths` extraction.
// - `hints.odin`: Hint 1/2 extraction and cross-language `compose_plan` / `output_prefix`.
// - `norm_path.odin`: RFC 9535 §2.7 normalized path formatting.
// - `eval.odin`: public evaluator API, `Run`, `Machine`, and explicit-stack frame lifecycle.
// - `step.odin`: segment, slice, wildcard, filter, and descendant stepping.
// - `fast.odin`: direct zero-frame fast paths for static chains, wildcards, slices, and simple filters.
// - `fast_descend.odin`: preorder flat-tape descendant scan for `$.prefix..name.suffix`.
// - `expr.odin`: filter expression evaluation, RFC 9535 comparisons, and I-Regexp execution/cache.
// - `embed.odin`: `query.Embed_Provider` adapter for `~jsonpath(...)`.

// Compile-time options.
Compile_Options :: struct {
	// Maximum nesting depth for parser/planner frames: 0 defaults to `tape.DEFAULT_DEPTH` (10,000).
	max_depth: int,
}

Error_Kind :: enum u8 {
	None,
	Syntax,
	Type,
	Depth,
	Memory,
}

// Structured compile error with byte offset into the source query and static message.
Compile_Error :: struct {
	kind:    Error_Kind,
	offset:  int,
	message: string,
}

// RFC 9535 §2.4 expression types.
@(private)
Expr_Type :: enum u8 {
	Value,
	Logical,
	Nodes,
}

// Segment kinds (child vs descendant).
@(private)
Segment_Kind :: enum u8 {
	Child,
	Descendant,
}

@(private)
Segment :: struct {
	selectors:         []Selector,
	kind:              Segment_Kind,
	// True when parsed as a bracketed segment with whitespace inside `[ ... ]`, which disqualifies
	// it from RFC 9535 §2.3.5.1 `singular-query` (`name-segment` / `index-segment` forbid inner S).
	has_bracket_space: bool,
	// True when parsed as `.member-name-shorthand` (always singular-eligible if `kind == .Child`).
	shorthand:         bool,
}

@(private)
Selector_Kind :: enum u8 {
	Name,
	Wildcard,
	Index,
	Slice,
	Filter,
}

@(private)
Selector :: struct {
	name:      string, // `.Name`
	index:     i64,    // `.Index`
	start:     i64,    // `.Slice`
	end:       i64,    // `.Slice`
	step:      i64,    // `.Slice` (default 1)
	filter:    ^Expr,  // `.Filter`
	kind:      Selector_Kind,
	has_start: bool,
	has_end:   bool,
	has_step:  bool,
}

// A query (either root `$` or relative `@` inside a filter expression).
@(private)
Query_Kind :: enum u8 {
	Root,
	Relative,
}

@(private)
Query :: struct {
	kind:        Query_Kind,
	segments:    []Segment,
	is_singular: bool,
}

@(private)
Compare_Op :: enum u8 {
	Eq,
	Ne,
	Lt,
	Le,
	Gt,
	Ge,
}

@(private)
Func_Kind :: enum u8 {
	Length,
	Count,
	Match,
	Search,
	Value,
}

@(private)
Expr_Kind :: enum u8 {
	Literal,
	Query,
	Or,
	And,
	Not,
	Paren,
	Compare,
	Func,
}

// Precompiled literal I-Regexp state for `match(s, "lit")` and `search(s, "lit")`.
@(private)
Compiled_Pattern_State :: enum u8 {
	Dynamic, // pattern argument is not a string literal
	Valid,   // statically compiled into `compiled_re`
	Invalid, // literal is invalid I-Regexp (RFC 9535: evaluates to LogicalFalse)
}

@(private)
Expr :: struct {
	kind:        Expr_Kind,
	type:        Expr_Type,
	op:          Compare_Op,             // `.Compare`
	func:        Func_Kind,              // `.Func`
	pat_state:   Compiled_Pattern_State, // `.Func` (`.Match` / `.Search`)
	literal:     query.Value,            // `.Literal` (frozen constant, unheld or arena-backed)
	query:       Query,                  // `.Query`
	a, b:        ^Expr,                  // `.Or`, `.And`, `.Not` (`a`), `.Paren` (`a`), `.Compare` (`a`, `b`)
	args:        []^Expr,                // `.Func`
	compiled_re: ^regex.Regex,           // `.Func` when `pat_state == .Valid`
}

// Immutable compiled JSONPath program. Safe to share across concurrent runs.
Program :: struct {
	arena:      mem.Dynamic_Arena,
	allocator:  runtime.Allocator, // arena allocator
	backing:    runtime.Allocator, // caller allocator for freeing `Program` and `plan`
	root:       Query,
	plan:       query.Plan,
	// Heap used solely to hold any frozen big-int literal constants inside the program.
	const_heap: query.Heap,
	has_heap:   bool,
}

// Frees `prog` and all memory owned by it (AST, precompiled regexes, plan, constant literals).
destroy_program :: proc(prog: ^Program) {
	if prog == nil {
		return
	}
	backing := prog.backing
	query.destroy_plan(&prog.plan)
	if prog.has_heap {
		query.heap_destroy(&prog.const_heap)
	}
	mem.dynamic_arena_destroy(&prog.arena)
	free(prog, backing)
}

// RFC 9535 §2.3.3.1 maximum safe integer magnitude: (2^53) - 1.
@(private)
MAX_SAFE_INT :: i64(9007199254740991)

// Returns the effective max depth for compilation.
@(private)
compile_depth_limit :: #force_inline proc "contextless" (opts: Compile_Options) -> int {
	return opts.max_depth if opts.max_depth > 0 else tape.DEFAULT_DEPTH
}
