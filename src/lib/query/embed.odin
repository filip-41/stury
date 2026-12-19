package query

import "base:runtime"
import "core:strings"
import "stury:lib/core/tape"

// Cross-language query composition contract (`~sql(...)`, `~jq(...)`, `~jsonpath(...)`, `~css(...)`, `~xpath(...)`, `~sq(...)`, `~peg(...)`).
// Callers assemble a stack-allocated `Embed_Registry` at compile time, and each compiled `Embed_Program`
// copies its `Embed_Provider` by value so query frontends stay decoupled with no global state.

@(private = "file")
DEFAULT_MAX_EMBED_DEPTH :: u8(8)
@(private = "file")
HARD_MAX_EMBED_DEPTH    :: u8(32)

Embed_Lang :: enum u8 {
	Jq,
	Sql,
	Jsonpath,
	Css,
	Xpath,
	Sq,
	Peg,
}

Embed_Role :: enum u8 {
	Transform, // jq `~lang(...)`
	Table,     // SQL `FROM ~lang(...)` / `JOIN ~lang(...)`
	Scalar,    // SQL expression `~lang(...)`
}

Compile_Error_Kind :: enum u8 {
	None,
	Unsupported_Lang,
	Syntax,
	Semantic,
	Depth,
	Memory,
}

Compile_Error :: struct {
	kind:          Compile_Error_Kind,
	offset:        int,    // byte offset inside the query string
	message:       string, // owned by compile allocator when `message_owned`
	message_owned: bool,
	allocator:     runtime.Allocator,
}

destroy_compile_error :: proc(err: ^Compile_Error) {
	if err == nil {
		return
	}
	if err.message_owned && len(err.message) > 0 && err.allocator.procedure != nil {
		delete(err.message, err.allocator)
	}
	err^ = {}
}

// Clones `msg` into `allocator` to build an owned `Compile_Error`, falling back to `.Memory` on OOM.
compile_error :: proc(kind: Compile_Error_Kind, offset: int, msg: string, allocator: runtime.Allocator) -> Compile_Error {
	cloned, merr := strings.clone(msg, allocator)
	if merr != nil {
		return {kind = .Memory, offset = offset, message = "out of memory"}
	}
	return {kind = kind, offset = offset, message = cloned, message_owned = true, allocator = allocator}
}

// Builds a `tape.Budget` from `steps_remaining`; returns `ok = false` when a non-nil counter is already exhausted.
embed_step_budget :: #force_inline proc "contextless" (steps_remaining: ^u64) -> (budget: tape.Budget, ok: bool) {
	if steps_remaining != nil {
		if steps_remaining^ == 0 {
			return {}, false
		}
		budget.steps = steps_remaining^
	}
	return budget, true
}

// Writes remaining steps from `sb` back to `steps_remaining` after an embedded query run.
embed_step_budget_finish :: #force_inline proc "contextless" (steps_remaining: ^u64, sb: ^Step_Budget) {
	if steps_remaining == nil || sb == nil {
		return
	}
	if rem, limited := step_budget_remaining(sb); limited {
		steps_remaining^ = min(steps_remaining^, rem)
	}
}

// Output-capped emit wrapper shared by embedded language providers (`jq`, `jsonpath`, `xpath`, `css`).
Embed_Emit_Limit :: struct {
	emit:        Emit_Proc,
	emit_data:   rawptr,
	max_outputs: u64,
	emitted:     u64,
}

embed_emit_limited :: proc(w: ^Embed_Emit_Limit, v: Value) -> bool {
	if !w.emit(w.emit_data, v) {
		return false
	}
	w.emitted += 1
	return w.max_outputs == 0 || w.emitted < w.max_outputs
}

Run_End :: enum u8 {
	Done,
	Stopped,
	Tainted,
	Exceeded,
	Failed,
}

Embed_Var :: struct {
	name:   string,
	value:  Value, // borrowed; provider retains if stored
	is_aux: bool,  // true for `--with` / URI auxiliary table bindings; false for lexical `$var` / arg-2 params
}

// Output callback. Receives an owned `value` (callee transfers ownership to callback).
// Return false to stop early.
Emit_Proc :: #type proc(data: rawptr, value: Value) -> bool

Embed_Compile_Request :: struct {
	src:             string,          // decoded literal query string
	registry:        ^Embed_Registry, // valid ONLY during compile(); never retained
	embed_depth:     u8,
	max_embed_depth: u8,              // 0 => DEFAULT_MAX_EMBED_DEPTH
	max_depth:       int,             // AST depth limit (0 => frontend default)
	aux_names:       []string,        // visible outer `--with` aux source names
	visible_vars:    []string,        // visible outer lexical/global `$var` names (jq -> ~sql)
	has_dynamic_aux: bool,            // true when 2nd-arg binding object keys are dynamic at compile time
	provider_config: u32,             // forwarded from `Embed_Provider.config`
	allocator:       runtime.Allocator,
}

Embed_Compile_Result :: struct {
	handle:          rawptr,   // immutable thread-safe compiled program handle
	referenced_vars: []string, // outer `$var` / aux names referenced by this embed (owned by allocator)
	uses_where:      bool,
	uses_facts:      bool,
}

// Optional host callbacks forwarded to embedded queries and codec builtins (nil fields fall back to pure defaults).
Embed_Host :: struct {
	data:       rawptr,
	debug:      proc(data: rawptr, v: Value, h: ^Heap),
	stderr:     proc(data: rawptr, v: Value, h: ^Heap),
	now:        proc(data: rawptr) -> f64,
	random:     proc(data: rawptr, bytes: []u8),
	parse_json: proc(data: rawptr, src: []u8, budget: tape.Budget, alloc: runtime.Allocator) -> (tape.Document, tape.Error),
	decode:     proc(data: rawptr, h: ^Heap, fmt_name: string, input: Value, budget: tape.Budget) -> (val: Value, status: Status),
	encode:     proc(data: rawptr, h: ^Heap, fmt_name: string, input: Value, budget: tape.Budget) -> (out: Value, status: Status),
}

Embed_Run_Request :: struct {
	handle:          rawptr,
	h:               ^Heap,
	input:           Value,       // borrowed input value (`.` or target column/doc)
	vars:            []Embed_Var, // captured `$vars` and/or aux table bindings
	max_outputs:     u64,         // 0 = unbounded; 1 for first/EXISTS; 2 for SQL strict scalar
	steps_remaining: ^u64,        // nil = unlimited; updated in place on return
	cancel:          ^u32,
	embed_depth:          u8,
	max_embed_depth:      u8,
	keep_origins:         bool,
	allow_partial_output: bool,        // caller enforces `!value_has_partial` on its own final outputs
	host:                 ^Embed_Host, // optional host hooks (now, random, parse_json, debug, stderr)
	err_msg:         ^string,     // optional static/heap-owned error detail on `.Failed`
	err_msg_owned:   ^bool,       // optional flag indicating whether `err_msg^` must be freed via `heap_allocator(h)`
}

Embed_Provider :: struct {
	compile:       proc(req: Embed_Compile_Request) -> (res: Embed_Compile_Result, err: Compile_Error),
	destroy:       proc(handle: rawptr, allocator: runtime.Allocator),
	// Demand composition: given what the outer query reads of each output (`out_need`),
	// returns the composed `Plan` over the embedded query's input (and any aux sources).
	compose_plan:  proc(handle: rawptr, out_need: Source_Demand, aux_names: []string, alloc: runtime.Allocator) -> (plan: Plan, ok: bool),
	// Static root-relative access paths for `check --filter`.
	static_paths:  proc(handle: rawptr, alloc: runtime.Allocator) -> (paths: []Demand_Path, err: runtime.Allocator_Error),
	// Optional static output path prefix (e.g. `.items[]` -> `[Name("items"), All{}]`)
	// so outer SQL `FROM ~jq(...)` / `FROM ~jsonpath(...)` can statically check columns against the schema.
	output_prefix: proc(handle: rawptr, alloc: runtime.Allocator) -> (steps: []tape.Step, ok: bool, err: runtime.Allocator_Error),
	// Executes `handle` on `req.input`, pushing owned `Value`s to `emit`.
	run:           proc(req: Embed_Run_Request, emit: Emit_Proc, emit_data: rawptr) -> Run_End,
	// Provider-defined configuration bits forwarded into `Embed_Compile_Request.provider_config`.
	config:        u32,
}

// Optional compile-time warning callback (valid ONLY during compile(); never retained).
Embed_Warning_Proc :: #type proc(data: rawptr, lang: Embed_Lang, line, col: int, message: string)

// Stack-allocated compile-time dispatch table (no global state).
Embed_Registry :: struct {
	providers:    [Embed_Lang]Embed_Provider,
	warning_cb:   Embed_Warning_Proc,
	warning_data: rawptr,
}

// Self-contained immutable embedded program stored inside outer `jq.Program` or `sql.Program`.
// Copies `Embed_Provider` by value so outer programs never hold a dangling pointer to a stack `Embed_Registry`.
Embed_Program :: struct {
	lang:            Embed_Lang,
	provider:        Embed_Provider,
	handle:          rawptr,
	src_brief:       string,   // single-line truncated preview (<= 60 bytes) for `--explain`
	referenced_vars: []string, // owned by `allocator`
	uses_where:      bool,
	uses_facts:      bool,
	allocator:       runtime.Allocator,
}

// Plan-level summary of an embedded query for `--explain` formatting.
Embed_Plan_Summary :: struct {
	lang:       Embed_Lang,
	role:       Embed_Role,
	target:     string,               // owned by `Plan.allocator` (e.g. "main", "aux users", "col payload", ".")
	src_brief:  string,               // owned by `Plan.allocator`
	demand:     Source_Demand,        // owned by `demand.allocator`
	serial_why: []string,             // slice owned by `Plan.allocator` (elements borrowed static strings)
	children:   []Embed_Plan_Summary, // nested embeds, owned by `Plan.allocator`
}

// Lowercase name of `lang`.
embed_lang_name :: proc "contextless" (lang: Embed_Lang) -> string {
	switch lang {
	case .Jq:       return "jq"
	case .Sql:      return "sql"
	case .Jsonpath: return "jsonpath"
	case .Css:      return "css"
	case .Xpath:    return "xpath"
	case .Sq:       return "sq"
	case .Peg:      return "peg"
	}
	return "unknown"
}

// Lowercase name of `role` for `--explain`.
embed_role_name :: proc "contextless" (role: Embed_Role) -> string {
	switch role {
	case .Transform: return "transform"
	case .Table:     return "table"
	case .Scalar:    return "scalar"
	}
	return "embed"
}

// Resolves `tag` (without the leading `~`) into an `Embed_Lang`.
// When `is_format` is true, `tag` is a known data format name and callers should report the targeted guardrail error.
embed_lang_from_tag :: proc "contextless" (tag: string, case_insensitive := false) -> (lang: Embed_Lang, is_format: bool, ok: bool) {
	eq :: #force_inline proc "contextless" (a, b: string, ci: bool) -> bool {
		if len(a) != len(b) {
			return false
		}
		if !ci {
			return a == b
		}
		for i in 0 ..< len(a) {
			ca := a[i]
			if ca >= 'A' && ca <= 'Z' {
				ca += 'a' - 'A'
			}
			if ca != b[i] {
				return false
			}
		}
		return true
	}

	if eq(tag, "jq", case_insensitive) {
		return .Jq, false, true
	}
	if eq(tag, "sql", case_insensitive) {
		return .Sql, false, true
	}
	if eq(tag, "jsonpath", case_insensitive) {
		return .Jsonpath, false, true
	}
	if eq(tag, "css", case_insensitive) {
		return .Css, false, true
	}
	if eq(tag, "xpath", case_insensitive) {
		return .Xpath, false, true
	}
	if eq(tag, "sq", case_insensitive) {
		return .Sq, false, true
	}
	if eq(tag, "peg", case_insensitive) {
		return .Peg, false, true
	}

	// Format-name guardrail (always case-insensitive so `~JSON` and `~json` both get the targeted message).
	if eq(tag, "json", true) || eq(tag, "jsonc", true) || eq(tag, "json5", true) ||
	   eq(tag, "ndjson", true) || eq(tag, "yaml", true) || eq(tag, "yml", true) ||
	   eq(tag, "toml", true) || eq(tag, "xml", true) || eq(tag, "html", true) ||
	   eq(tag, "csv", true) || eq(tag, "tsv", true) || eq(tag, "cbor", true) ||
	   eq(tag, "msgpack", true) || eq(tag, "parquet", true) || eq(tag, "arrow", true) {
		return .Jq, true, false
	}
	return .Jq, false, false
}

// Effective embed depth cap clamped to `HARD_MAX_EMBED_DEPTH`.
effective_embed_depth :: #force_inline proc "contextless" (max_embed_depth: u8) -> u8 {
	cap_d := DEFAULT_MAX_EMBED_DEPTH if max_embed_depth == 0 else max_embed_depth
	return min(cap_d, HARD_MAX_EMBED_DEPTH)
}

// Clones every string in `src` into a newly allocated slice, rolling back cleanly on OOM.
clone_strings :: proc(src: []string, allocator: runtime.Allocator) -> (out: []string, err: runtime.Allocator_Error) {
	if len(src) == 0 {
		return nil, nil
	}
	out = make([]string, len(src), allocator) or_return
	for s, i in src {
		cl, cerr := strings.clone(s, allocator)
		if cerr != nil {
			for j in 0 ..< i { delete(out[j], allocator) }
			delete(out, allocator)
			return nil, cerr
		}
		out[i] = cl
	}
	return out, nil
}

// Returns a single-line preview of `src` truncated to <= 60 bytes for `--explain`, allocated exact-size,
// never splitting a multi-byte UTF-8 sequence.
@(private)
embed_brief :: proc(src: string, allocator: runtime.Allocator) -> (brief: string, err: runtime.Allocator_Error) {
	MAX_BRIEF :: 60
	buf: [MAX_BRIEF]u8
	n := 0
	in_ws := false
	truncated := false
	for i := 0; i < len(src); {
		b := src[i]
		if b == '\n' || b == '\r' || b == '\t' || b == ' ' {
			i += 1
			if n == 0 || in_ws {
				continue
			}
			in_ws = true
			if n >= MAX_BRIEF - 3 {
				truncated = true
				break
			}
			buf[n] = ' '
			n += 1
			continue
		}
		in_ws = false
		_, w, _ := utf8_sequence(src, i)
		if n + w > MAX_BRIEF - 3 {
			truncated = true
			break
		}
		copy(buf[n:n + w], src[i:i + w])
		n += w
		i += w
	}
	for n > 0 && buf[n - 1] == ' ' {
		n -= 1
	}
	total := n + 3 if truncated else n
	if total == 0 {
		return "", nil
	}
	out := make([]u8, total, allocator) or_return
	copy(out[:n], buf[:n])
	if truncated {
		out[n] = '.'
		out[n + 1] = '.'
		out[n + 2] = '.'
	}
	return string(out), nil
}

// Compiles an embedded query through `reg` with uniform depth-limit checks and copies the provider by value.
compile_embed :: proc(
	reg: ^Embed_Registry,
	lang: Embed_Lang,
	req: Embed_Compile_Request,
) -> (prog: Embed_Program, err: Compile_Error) {
	cap_d := effective_embed_depth(req.max_embed_depth)
	if req.embed_depth >= cap_d {
		return {}, {kind = .Depth, message = "embedded query nesting limit exceeded"}
	}
	if reg == nil {
		return {}, {kind = .Unsupported_Lang, message = "embedded queries are not enabled in this compile context"}
	}
	prov := reg.providers[lang]
	if prov.compile == nil || prov.run == nil {
		return {}, {kind = .Unsupported_Lang, message = "embedded query language is not registered"}
	}
	sub_req := req
	sub_req.registry = reg
	sub_req.embed_depth = req.embed_depth + 1
	sub_req.max_embed_depth = cap_d
	sub_req.provider_config = prov.config
	cres, cerr := prov.compile(sub_req)
	if cerr.kind != .None {
		return {}, cerr
	}
	brief, berr := embed_brief(req.src, req.allocator)
	if berr != nil {
		if prov.destroy != nil && cres.handle != nil {
			prov.destroy(cres.handle, req.allocator)
		}
		for v in cres.referenced_vars {
			delete(v, req.allocator)
		}
		delete(cres.referenced_vars, req.allocator)
		return {}, {kind = .Memory, message = "out of memory"}
	}
	return {
		lang            = lang,
		provider        = prov,
		handle          = cres.handle,
		src_brief       = brief,
		referenced_vars = cres.referenced_vars,
		uses_where      = cres.uses_where,
		uses_facts      = cres.uses_facts,
		allocator       = req.allocator,
	}, {}
}

destroy_embed_program :: proc(ep: ^Embed_Program) {
	if ep == nil {
		return
	}
	if ep.handle != nil && ep.provider.destroy != nil {
		ep.provider.destroy(ep.handle, ep.allocator)
	}
	if len(ep.src_brief) > 0 && ep.allocator.procedure != nil {
		delete(ep.src_brief, ep.allocator)
	}
	if ep.allocator.procedure != nil {
		for v in ep.referenced_vars {
			delete(v, ep.allocator)
		}
		delete(ep.referenced_vars, ep.allocator)
	}
	ep^ = {}
}

@(private)
destroy_embed_plan_summary :: proc(s: ^Embed_Plan_Summary, allocator: runtime.Allocator) {
	if s == nil {
		return
	}
	if allocator.procedure != nil {
		delete(s.target, allocator)
		delete(s.src_brief, allocator)
		delete(s.serial_why, allocator)
		for &c in s.children {
			destroy_embed_plan_summary(&c, allocator)
		}
		delete(s.children, allocator)
	}
	destroy_source_demand(&s.demand)
	s^ = {}
}

// Clones an `Embed_Plan_Summary` tree into `allocator`.
@(private = "file")
clone_embed_plan_summary :: proc(src: ^Embed_Plan_Summary, allocator: runtime.Allocator) -> (dst: Embed_Plan_Summary, err: runtime.Allocator_Error) {
	if src == nil {
		return {}, nil
	}
	defer if err != nil {
		destroy_embed_plan_summary(&dst, allocator)
	}
	dst.lang = src.lang
	dst.role = src.role
	if len(src.target) > 0 {
		dst.target = strings.clone(src.target, allocator) or_return
	}
	if len(src.src_brief) > 0 {
		dst.src_brief = strings.clone(src.src_brief, allocator) or_return
	}
	dst.demand = clone_source_demand(src.demand, allocator)
	if len(src.serial_why) > 0 {
		dst.serial_why = make([]string, len(src.serial_why), allocator) or_return
		copy(dst.serial_why, src.serial_why)
	}
	if len(src.children) > 0 {
		dst.children = clone_embed_summaries(src.children, allocator) or_return
	}
	return dst, nil
}

// Clones a `Source_Demand` into `allocator` (copying path steps when `.Partial`).
clone_source_demand :: proc(src: Source_Demand, allocator: runtime.Allocator) -> Source_Demand {
	if src.mode == .Partial {
		return finalize_source_demand(src.paths, src.facts, allocator)
	}
	return {mode = src.mode, facts = src.facts, reason = src.reason, allocator = allocator}
}

// Clones a slice of `Embed_Plan_Summary` trees into `allocator` with all-or-nothing cleanup on OOM.
clone_embed_summaries :: proc(src: []Embed_Plan_Summary, allocator: runtime.Allocator) -> (dst: []Embed_Plan_Summary, err: runtime.Allocator_Error) {
	if len(src) == 0 {
		return nil, nil
	}
	out := make([]Embed_Plan_Summary, len(src), allocator) or_return
	built := 0
	defer if err != nil {
		for i in 0 ..< built {
			destroy_embed_plan_summary(&out[i], allocator)
		}
		delete(out, allocator)
	}
	for &s, i in src {
		out[i] = clone_embed_plan_summary(&s, allocator) or_return
		built = i + 1
	}
	return out, nil
}

// True when `v` is absent or null, whether represented inline or as a `tape.Document` `.Node`.
is_null_or_absent :: #force_inline proc "contextless" (v: Value) -> bool {
	k := type_of(v)
	return k == .Null || k == .Absent
}
