package engine

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:time"
import "stury:formats/json"
import "stury:lib/core/tape"
import "stury:lib/query"

// Human-readable `--explain` formatting and `--plan-out`/`--plan-file` pin serialization.

@(private = "file", rodata)
FRAMING_NAMES := [Framing]string {
	.Single       = "single",
	.Lines        = "lines",
	.Seq          = "seq",
	.Elements     = "elements",
	.Members      = "members",
	.Concatenated = "concatenated",
}

@(private = "file", rodata)
ROUTE_NAMES := [Route_Kind]string {
	.Whole             = "whole",
	.Scan              = "scan",
	.Records_Serial    = "records_serial",
	.Records_Parallel  = "records_parallel",
	.Spine_Parallel    = "spine_parallel",
	.Projection_Direct = "projection_direct",
	.Conditional_Whole = "conditional_whole",
	.Fold              = "fold",
	.Files_Parallel    = "files_parallel",
	.Unsupported       = "unsupported",
}

@(private = "file")
hint_name_of :: proc "contextless" (kind: Route_Kind) -> string {
	#partial switch kind {
	case .Spine_Parallel:    return "spine_split"
	case .Projection_Direct: return "projection_direct"
	case .Conditional_Whole: return "conditional_whole"
	case .Fold:              return "fold"
	}
	return "none"
}

@(private = "file", rodata)
DEMAND_KIND_NAMES := [query.Demand_Mode]string {
	.None    = "none",
	.Partial = "partial",
	.Whole   = "whole",
}

@(private = "file", rodata)
WHY_TEXT := [Route_Why]string {
	.Edit_Needs_Layout     = "edit/fmt/in-place requires full document layout",
	.Format_No_Scan        = "input format does not support partial scan (built whole)",
	.All_Unbounded         = "all demand steps are unbounded wildcards (cheaper whole)",
	.Serial_Program        = "serial program property prevents parallel execution",
	.Eval_Ctx_Serial       = "unsynchronized evaluation context requires serial execution",
	.Dups_Need_Build       = "duplicate-key policy requires full container build",
	.Force_Whole           = "caller forced whole document build",
	.Facts_Need_Scan       = "output comments/facts keep facts along scanned paths",
	.Facts_Need_Whole      = "comments/facts requested on non-scannable format",
	.Slurp_Whole           = "slurp collects all inputs into a single array",
	.Raw_Lines             = "raw input reads each line as a string",
	.Demand_Whole          = "program demand requires the whole value",
	.Demand_None           = "program reads no fields from main input",
	.Where_Needs_Evaluator = "source provenance (--where) requires evaluator",
	.No_Runner             = "no multi-thread worker pool supplied",
	.Input_Too_Small       = "input below parallel size threshold",
	.Partial_Demand        = "partial demand scans only needed paths",
	.Projection_Direct_Hit = "Hint 2: direct projection emits leaf values without evaluator",
	.Conditional_Whole_Hit = "Hint 3: conditional whole scans predicate before building whole",
	.Fold_Hit              = "Hint 4: structural fold avoids building intermediate collections",
	.Spine_Split_Hit       = "Hint 1: per-element array split fans elements across worker pool",
	.Records_Framing       = "framed input iterates record by record",
	.Parallel_Worker_Pool  = "executes in parallel across worker pool",
	.Many_Files              = "multiple files dispatched across worker pool",
	.Unknown_Spec            = "unrecognized format specification",
	.Hint_No_Eval_Each       = "split hint ignored: no eval_each",
	.Hint_No_Eval_Each_Count = "split hint ignored: no eval_each_count",
	.Hint_No_Emit_Total      = "hint ignored: no emit_total",
	.Hint_No_Spine_Collect   = "split hint ignored: no spine_collect",
	.Hint_No_Eval_Pred       = "conditional_whole hint ignored: no eval_pred",
}

explain_to :: proc(b: ^strings.Builder, plan: ^query.Plan, decision: ^Decision) {
	if decision == nil {
		return
	}
	fmt.sbprintf(b, "format: %s (%s), framing: %s\n", decision.entry.title, decision.entry.name, FRAMING_NAMES[decision.framing])
	if plan != nil {
		format_plan(b, plan)
	}
	fmt.sbprintf(
		b,
		"route: %s (hint=%s, parallel=%s, facts=%s, origins=%s)\n",
		ROUTE_NAMES[decision.kind],
		hint_name_of(decision.kind),
		"yes" if decision.parallel else "no",
		"yes" if decision.keep_facts else "no",
		"yes" if decision.keep_origins else "no",
	)
	fmt.sbprintf(b, "why: %s\n", WHY_TEXT[decision.primary_why])
	for w in Route_Why {
		if w != decision.primary_why && w in decision.whys {
			fmt.sbprintf(b, "because: %s\n", WHY_TEXT[w])
		}
	}
}

@(require_results)
explain :: proc(plan: ^query.Plan, decision: ^Decision, allocator := context.allocator) -> string {
	b := strings.builder_make_len_cap(0, 256, allocator)
	explain_to(&b, plan, decision)
	return strings.to_string(b)
}

@(private = "file", rodata)
GRAIN_NAMES := [tape.Grain]string {
	.Whole  = "whole",
	.Keys   = "keys",
	.Exists = "exists",
}

@(private = "file", rodata)
REASON_NAMES := [query.Whole_Reason]string {
	.None           = "",
	.Identity       = "reads whole input",
	.Dynamic_Step   = "dynamic path step",
	.Dynamic_Call   = "dynamic or recursive call",
	.Analysis_Cap   = "analysis cap reached",
	.All_Steps_Only = "all-element walk cheaper whole",
	.Too_Wide       = "demand too wide",
	.Stream_Mode    = "streaming mode",
	.Whole_Op       = "whole-value operation",
}

@(private = "file", rodata)
SPLIT_NAMES := [query.Split_Kind]string {
	.None    = "none",
	.Stream  = "stream",
	.Collect = "collect",
	.Length  = "length",
	.Reduce  = "reduce",
}

@(private = "file", rodata)
PROJ_NAMES := [query.Projection_Shape]string {
	.None   = "none",
	.Single = "single",
	.Stream = "stream",
	.Array  = "array",
	.Object = "object",
}

@(private = "file", rodata)
CMP_NAMES := [query.Compare_Op]string {
	.None = "",
	.Eq   = "==",
	.Ne   = "!=",
	.Lt   = "<",
	.Le   = "<=",
	.Gt   = ">",
	.Ge   = ">=",
}

@(private = "file", rodata)
FOLD_NAMES := [query.Fold_Kind]string {
	.None     = "none",
	.Count    = "count",
	.Count_If = "count_if",
	.First    = "first",
	.Last     = "last",
	.Index    = "index",
}

@(private = "file")
format_plan :: proc(b: ^strings.Builder, p: ^query.Plan) {
	strings.write_string(b, "source main: ")
	format_source_demand(b, &p.main)
	strings.write_byte(b, '\n')
	for &extra in p.extra {
		fmt.sbprintf(b, "source %s: ", extra.name)
		format_source_demand(b, &extra.demand)
		strings.write_byte(b, '\n')
	}
	for &aux in p.aux {
		fmt.sbprintf(b, "aux %s: ", aux.name)
		format_source_demand(b, &aux.demand)
		strings.write_byte(b, '\n')
	}
	if len(p.embeds) > 0 {
		format_embed_summaries(b, p.embeds)
	}
	if len(p.serial_why) > 0 {
		strings.write_string(b, "serial:")
		for why, i in p.serial_why {
			strings.write_string(b, " " if i == 0 else ", ")
			strings.write_string(b, why)
		}
		strings.write_byte(b, '\n')
	}
	if p.hints.split.kind != .None {
		sp := &p.hints.split
		fmt.sbprintf(b, "hint split (%s): ", SPLIT_NAMES[sp.kind])
		format_steps(b, sp.prefix)
		if sp.kind != .Length {
			strings.write_string(b, "[]")
		}
		if sp.each_demand.mode != .None {
			strings.write_string(b, " each=")
			format_source_demand(b, &sp.each_demand)
		}
		strings.write_byte(b, '\n')
	}
	if p.hints.projection.shape != .None {
		pr := &p.hints.projection
		fmt.sbprintf(b, "hint projection (%s):", PROJ_NAMES[pr.shape])
		for f, i in pr.fields {
			strings.write_string(b, " " if i == 0 else ", ")
			if pr.shape == .Object {
				fmt.sbprintf(b, "%s=", f.key)
			}
			format_steps(b, f.path)
		}
		strings.write_byte(b, '\n')
	}
	if p.hints.conditional.active {
		cw := &p.hints.conditional
		strings.write_string(b, "hint conditional_whole: pred=")
		format_source_demand(b, &cw.pred_demand)
		if cw.cmp.op != .None {
			strings.write_string(b, " cmp=")
			format_steps(b, cw.cmp.path)
			fmt.sbprintf(b, " %s ...", CMP_NAMES[cw.cmp.op])
		}
		strings.write_byte(b, '\n')
	}
	if p.hints.fold.kind != .None {
		fh := &p.hints.fold
		fmt.sbprintf(b, "hint fold (%s): ", FOLD_NAMES[fh.kind])
		if fh.source == .Records {
			strings.write_string(b, "records")
		} else {
			format_steps(b, fh.prefix)
		}
		if fh.kind == .Index {
			fmt.sbprintf(b, " index=%d", fh.index)
		}
		if fh.kind == .Count_If && fh.pred != nil {
			strings.write_string(b, " pred=")
			format_source_demand(b, &fh.pred.pred_demand)
		}
		strings.write_byte(b, '\n')
	}
}

@(private = "file", cold)
format_embed_summaries :: #force_no_inline proc(b: ^strings.Builder, embeds: []query.Embed_Plan_Summary) {
	if len(embeds) == 0 {
		return
	}
	Frame :: struct {
		items: []query.Embed_Plan_Summary,
		idx:   int,
	}
	alloc := b.buf.allocator if b.buf.allocator.procedure != nil else context.allocator
	stack := make([dynamic]Frame, 0, 8, alloc)
	defer delete(stack)
	if _, err := append(&stack, Frame{items = embeds}); err != nil {
		return
	}
	for len(stack) > 0 {
		top := &stack[len(stack) - 1]
		if top.idx >= len(top.items) {
			pop(&stack)
			continue
		}
		em := &top.items[top.idx]
		cur_indent := len(stack) - 1
		top.idx += 1
		for _ in 0 ..< cur_indent {
			strings.write_string(b, "  ")
		}
		tgt := em.target if len(em.target) > 0 else "_"
		fmt.sbprintf(
			b,
			"embed [%s %s] ~%s(%q): ",
			query.embed_role_name(em.role),
			tgt,
			query.embed_lang_name(em.lang),
			em.src_brief,
		)
		format_source_demand(b, &em.demand)
		strings.write_byte(b, '\n')
		if len(em.children) > 0 {
			if _, err := append(&stack, Frame{items = em.children}); err != nil {
				return
			}
		}
	}
}

@(private = "file")
format_source_demand :: proc(b: ^strings.Builder, s: ^query.Source_Demand) {
	switch s.mode {
	case .None:
		strings.write_string(b, "none")
	case .Whole:
		strings.write_string(b, "whole")
		if s.facts {
			strings.write_string(b, "+facts")
		}
		if s.reason != .None {
			fmt.sbprintf(b, " (%s)", REASON_NAMES[s.reason])
		}
	case .Partial:
		strings.write_string(b, "partial")
		if s.facts {
			strings.write_string(b, "+facts")
		}
		strings.write_string(b, " [")
		for path, i in s.paths {
			if i > 0 {
				strings.write_string(b, ", ")
			}
			format_steps(b, path.steps)
			if path.grain != .Whole {
				fmt.sbprintf(b, ":%s", GRAIN_NAMES[path.grain])
			}
			if path.limit > 0 {
				fmt.sbprintf(b, "(limit=%d)", path.limit)
			}
		}
		strings.write_byte(b, ']')
	}
}

append_step_text :: proc(b: ^strings.Builder, s: tape.Step, bracket_quote := false, show_bounds := true) {
	switch step in s {
	case tape.Name:
		if is_simple_ident(string(step)) {
			strings.write_byte(b, '.')
			strings.write_string(b, string(step))
		} else if bracket_quote {
			fmt.sbprintf(b, "[%q]", string(step))
		} else {
			fmt.sbprintf(b, ".%q", string(step))
		}
	case tape.Index:
		fmt.sbprintf(b, "[%d]", int(step))
	case tape.All:
		if show_bounds && step.limit > 0 {
			fmt.sbprintf(b, "[:%d][]", step.limit)
		} else {
			strings.write_string(b, "[]")
		}
	case tape.Slice:
		if !show_bounds {
			strings.write_string(b, "[:]")
			return
		}
		if hi, has_hi := step.hi.?; has_hi {
			fmt.sbprintf(b, "[%d:%d]", step.lo, hi)
		} else {
			fmt.sbprintf(b, "[%d:]", step.lo)
		}
		if step.limit > 0 {
			fmt.sbprintf(b, "[:%d]", step.limit)
		}
	case tape.Descend:
		strings.write_string(b, "..")
	}
}

@(private = "file")
format_steps :: proc(b: ^strings.Builder, steps: []tape.Step) {
	if len(steps) == 0 {
		strings.write_byte(b, '.')
		return
	}
	for s in steps {
		append_step_text(b, s)
	}
}

Plan_Pin :: struct {
	route:       string,
	framing:     string,
	parallel:    bool,
	hint:        string,
	demand_kind: string,
	format:      string,
	owned:       bool,
}

@(require_results)
plan_pin_of :: proc "contextless" (decision: ^Decision) -> Plan_Pin {
	if decision == nil {
		return {}
	}
	return {
		route       = ROUTE_NAMES[decision.kind],
		framing     = FRAMING_NAMES[decision.framing],
		parallel    = decision.parallel,
		hint        = hint_name_of(decision.kind),
		demand_kind = DEMAND_KIND_NAMES[decision.demand_mode],
		format      = decision.entry.name,
	}
}

destroy_plan_pin :: proc(pin: ^Plan_Pin, allocator := context.allocator) {
	if pin == nil {
		return
	}
	if pin.owned {
		delete(pin.route, allocator)
		delete(pin.framing, allocator)
		delete(pin.hint, allocator)
		delete(pin.demand_kind, allocator)
		delete(pin.format, allocator)
	}
	pin^ = {}
}

// Runtime execution actuals collected ONLY when `--explain-analyze` (or REPL `:analyze`) is active.
Exec_Stats :: struct {
	source:          string,
	bytes_in:        u64,
	bytes_scanned:   u64,
	nodes_built:     u64,
	records_scanned: u64,
	records_matched: u64,
	rows_pruned:     u64,
	elapsed_ms:      f64,
	read_ms:         f64,
	plan_ms:         f64,
	parse_ms:        f64,
	eval_ms:         f64,
	write_ms:        f64,
	fallback_reason: string,
}

stats_tick_now :: #force_inline proc "contextless" () -> time.Tick {
	when ODIN_ARCH == .wasm32 && ODIN_OS == .Freestanding {
		return {}
	} else {
		return time.tick_now()
	}
}

stats_tick_ms :: #force_inline proc "contextless" (t0: time.Tick) -> f64 {
	when ODIN_ARCH == .wasm32 && ODIN_OS == .Freestanding {
		return 0
	} else {
		return time.duration_milliseconds(time.tick_since(t0))
	}
}

@(private)
stats_add_nodes :: #force_inline proc "contextless" (s: ^Exec_Stats, n: u64) {
	if s != nil {
		s.nodes_built += n
	}
}

@(private)
stats_add_records :: #force_inline proc "contextless" (s: ^Exec_Stats, scanned, matched, pruned: u64) {
	if s != nil {
		s.records_scanned += scanned
		s.records_matched += matched
		s.rows_pruned += pruned
	}
}

@(private)
stats_flush :: #force_inline proc "contextless" (s: ^Exec_Stats, nodes, scanned, matched, pruned: u64) {
	stats_add_nodes(s, nodes)
	stats_add_records(s, scanned, matched, pruned)
}

stats_merge :: proc "contextless" (dst: ^Exec_Stats, src: Exec_Stats) {
	if dst == nil {
		return
	}
	dst.bytes_in += src.bytes_in
	dst.bytes_scanned += src.bytes_scanned
	dst.nodes_built += src.nodes_built
	dst.records_scanned += src.records_scanned
	dst.records_matched += src.records_matched
	dst.rows_pruned += src.rows_pruned
	dst.read_ms += src.read_ms
	dst.plan_ms += src.plan_ms
	dst.parse_ms += src.parse_ms
	dst.eval_ms += src.eval_ms
	dst.write_ms += src.write_ms
	if dst.fallback_reason == "" && src.fallback_reason != "" {
		dst.fallback_reason = src.fallback_reason
	}
}

@(private)
stats_set_fallback :: #force_inline proc "contextless" (s: ^Exec_Stats, reason: string) {
	if s != nil && reason != "" && s.fallback_reason == "" {
		s.fallback_reason = reason
	}
}

explain_analyze_to :: proc(b: ^strings.Builder, stats: ^Exec_Stats) {
	if stats == nil {
		return
	}
	src_label := stats.source if stats.source != "" else "<input>"
	fmt.sbprintf(
		b,
		"analyze (%s): bytes_in=%d bytes_scanned=%d nodes_built=%d records_scanned=%d records_matched=%d rows_pruned=%d elapsed_ms=%.3f read_ms=%.3f plan_ms=%.3f parse_ms=%.3f eval_ms=%.3f write_ms=%.3f",
		src_label,
		stats.bytes_in,
		stats.bytes_scanned,
		stats.nodes_built,
		stats.records_scanned,
		stats.records_matched,
		stats.rows_pruned,
		stats.elapsed_ms,
		stats.read_ms,
		stats.plan_ms,
		stats.parse_ms,
		stats.eval_ms,
		stats.write_ms,
	)
	if stats.fallback_reason != "" {
		fmt.sbprintf(b, " fallback=%s", stats.fallback_reason)
	}
	strings.write_byte(b, '\n')
}

@(require_results)
explain_pin_json :: proc(decision: ^Decision, allocator := context.allocator, stats: ^Exec_Stats = nil) -> string {
	pin := plan_pin_of(decision)
	buf := make([dynamic]u8, 0, 256 if stats != nil else 160, allocator)
	append(&buf, `{"route":`)
	_ = append_json_string(&buf, pin.route)
	append(&buf, `,"framing":`)
	_ = append_json_string(&buf, pin.framing)
	append(&buf, `,"parallel":true,"hint":` if pin.parallel else `,"parallel":false,"hint":`)
	_ = append_json_string(&buf, pin.hint)
	append(&buf, `,"demand_kind":`)
	_ = append_json_string(&buf, pin.demand_kind)
	append(&buf, `,"format":`)
	_ = append_json_string(&buf, pin.format)
	if stats != nil {
		append(&buf, `,"analyze":{`)
		af := true
		_ = jb_field_str(&buf, &af, "source", stats.source if stats.source != "" else "<input>")
		_ = jb_field_u64(&buf, &af, "bytes_in", stats.bytes_in)
		_ = jb_field_u64(&buf, &af, "bytes_scanned", stats.bytes_scanned)
		_ = jb_field_u64(&buf, &af, "nodes_built", stats.nodes_built)
		_ = jb_field_u64(&buf, &af, "records_scanned", stats.records_scanned)
		_ = jb_field_u64(&buf, &af, "records_matched", stats.records_matched)
		_ = jb_field_u64(&buf, &af, "rows_pruned", stats.rows_pruned)
		num_buf: [256]u8
		_ = jb_str(&buf, fmt.bprintf(
			num_buf[:],
			`,"elapsed_ms":%.3f,"stages_ms":{{"read":%.3f,"plan":%.3f,"parse":%.3f,"eval":%.3f,"write":%.3f}}`,
			stats.elapsed_ms,
			stats.read_ms,
			stats.plan_ms,
			stats.parse_ms,
			stats.eval_ms,
			stats.write_ms,
		))
		_ = jb_key(&buf, &af, "fallback_reason")
		if stats.fallback_reason != "" {
			_ = jb_json_string(&buf, stats.fallback_reason)
		} else {
			_ = jb_str(&buf, "null")
		}
		append(&buf, '}')
	}
	append(&buf, "}\n")
	return string(buf[:])
}

@(require_results)
parse_plan_pin_json :: proc(src: string, allocator := context.allocator) -> (pin: Plan_Pin, ok: bool) {
	doc, berr := json.build(transmute([]u8)src, .Json, {dups = .Refuse}, allocator)
	if berr != nil {
		return {}, false
	}
	defer tape.destroy(&doc)
	if len(doc.nodes) == 0 || doc.nodes[tape.ROOT].kind != .Object {
		return {}, false
	}

	Field_Bit :: enum u8 { Route, Framing, Parallel, Hint, Demand_Kind, Format }
	res := Plan_Pin{owned = true}
	seen: bit_set[Field_Bit; u8]
	ok_parse := false
	defer if !ok_parse {
		destroy_plan_pin(&res, allocator)
	}

	read_pin_str :: proc(doc: ^tape.Document, v: tape.Node_Index, seen: ^bit_set[Field_Bit; u8], bit: Field_Bit, dst: ^string, alloc: runtime.Allocator) -> bool {
		if bit in seen^ || doc.nodes[v].kind != .String {
			return false
		}
		dst^ = tape.node_text_read(doc.format, doc.src, doc.nodes[v], alloc) or_return
		seen^ += {bit}
		return true
	}

	end := tape.node_after(&doc, tape.ROOT)
	kbuf: [32]u8
	for k := tape.ROOT + 1; k < end; k = tape.node_after(&doc, k + 1) {
		v := k + 1
		key := tape.node_text(&doc, k, kbuf[:]) or_return
		switch key {
		case "route":       if !read_pin_str(&doc, v, &seen, .Route, &res.route, allocator) { return {}, false }
		case "framing":     if !read_pin_str(&doc, v, &seen, .Framing, &res.framing, allocator) { return {}, false }
		case "hint":        if !read_pin_str(&doc, v, &seen, .Hint, &res.hint, allocator) { return {}, false }
		case "demand_kind": if !read_pin_str(&doc, v, &seen, .Demand_Kind, &res.demand_kind, allocator) { return {}, false }
		case "format":      if !read_pin_str(&doc, v, &seen, .Format, &res.format, allocator) { return {}, false }
		case "parallel":
			vk := doc.nodes[v].kind
			if .Parallel in seen || (vk != .True && vk != .False) {
				return {}, false
			}
			res.parallel = vk == .True
			seen += {.Parallel}
		case "analyze":
			if doc.nodes[v].kind != .Object {
				return {}, false
			}
		case:
			return {}, false
		}
	}
	if seen != {.Route, .Framing, .Parallel, .Hint, .Demand_Kind, .Format} {
		return {}, false
	}
	ok_parse = true
	return res, true
}

@(private = "file")
pin_thread_equiv :: proc "contextless" (expected, actual: Plan_Pin) -> (route_equiv, hint_equiv: bool) {
	if expected.route == actual.route {
		return true, expected.hint == actual.hint
	}
	// `records_parallel` <-> `records_serial` differs only by worker threads.
	if (expected.route == "records_parallel" && actual.route == "records_serial") ||
	   (expected.route == "records_serial" && actual.route == "records_parallel") {
		return true, expected.hint == actual.hint
	}
	// `spine_parallel` (`spine_split`) <-> `scan`, `whole` (`none`), or `fold` (`fold`) with identical demand differs only by worker threads.
	is_serial_spine_alt :: #force_inline proc "contextless" (p: Plan_Pin) -> bool {
		return ((p.route == "scan" || p.route == "whole") && p.hint == "none") || (p.route == "fold" && p.hint == "fold")
	}
	if expected.demand_kind == actual.demand_kind &&
	   ((expected.route == "spine_parallel" && expected.hint == "spine_split" && is_serial_spine_alt(actual)) ||
	    (is_serial_spine_alt(expected) && actual.route == "spine_parallel" && actual.hint == "spine_split")) {
		return true, true
	}
	return false, expected.hint == actual.hint
}

@(require_results)
compare_plan_pin :: proc(expected, actual: Plan_Pin, diff_out: ^strings.Builder = nil, ignore_parallel := false) -> bool {
	matched := true
	check_str :: proc(b: ^strings.Builder, matched: ^bool, field, exp, got: string) {
		if exp == got {
			return
		}
		if b != nil {
			if !matched^ {
				strings.write_string(b, "; ")
			}
			fmt.sbprintf(b, "expected %s %s, got %s", field, exp, got)
		}
		matched^ = false
	}
	route_ok, hint_ok := false, false
	if ignore_parallel {
		route_ok, hint_ok = pin_thread_equiv(expected, actual)
	}
	if !route_ok {
		check_str(diff_out, &matched, "route", expected.route, actual.route)
	}
	check_str(diff_out, &matched, "framing", expected.framing, actual.framing)
	if !ignore_parallel {
		check_str(diff_out, &matched, "parallel", "true" if expected.parallel else "false", "true" if actual.parallel else "false")
	}
	if !hint_ok {
		check_str(diff_out, &matched, "hint", expected.hint, actual.hint)
	}
	check_str(diff_out, &matched, "demand_kind", expected.demand_kind, actual.demand_kind)
	check_str(diff_out, &matched, "format", expected.format, actual.format)
	return matched
}
