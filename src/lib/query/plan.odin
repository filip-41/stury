package query

import "base:runtime"
import "core:slice"
import "core:strings"
import "stury:lib/core/tape"

// The query contract shared by every query frontend and the execution engine: per-source demand (what parts of
// each input source a program reads), serial requirements, and optional execution hints
// (`Per_Element_Split`, `Projection_Template`, `Conditional_Whole`, `Fold_Hint`).

// Caps past which a demand degrades to `.Whole` so planning and scanning stay bounded.
MAX_DEMAND_PATHS :: 1024
MAX_DEMAND_NODES :: 4096

// Canonical `Plan.serial_why` reason strings shared by query frontends and the engine.
SERIAL_WHY_INPUTS   :: "inputs"
SERIAL_WHY_POSITION :: "position"
SERIAL_WHY_MESSAGES :: "messages"
SERIAL_WHY_HALTS    :: "halts"
SERIAL_WHY_RECURSES :: "recurses"

// How much of an input source a program needs.
Demand_Mode :: enum u8 {
	None,    // source is unused
	Partial, // `demand` holds the keep-set for a partial scan
	Whole,   // the whole document is needed
}

// Why a source demand settled on `.Whole`.
Whole_Reason :: enum u8 {
	None,
	Identity,       // reads the input whole
	Dynamic_Step,   // dynamic index/slice/path cannot be bounded
	Dynamic_Call,   // unknown/recursive/opaque operation
	Analysis_Cap,   // demand exceeded path/depth/memo budget
	All_Steps_Only, // demand has only unbounded `[]` steps; building whole is cheaper
	Too_Wide,       // path or trie node cap, the shallow fanout cost rule, or an allocation failure
	Stream_Mode,    // the program reads the input as a stream of events
	Whole_Op,       // mutation or whole-value builtin
}

// One normalized demand path kept beside the compiled `tape.Demand` for cost decisions and plan listings.
// String names in `Name` steps borrow the program's memory.
Demand_Path :: struct {
	steps: []tape.Step,
	grain: tape.Grain,
	limit: int,    // 0 for all answers
	attr:  string, // optional XML attribute name accessed on the reached value (`static_paths`-only; ignored by `Need` and `finalize_source_demand`)
}

// What a program reads of one input source.
Source_Demand :: struct {
	demand:    tape.Demand,
	paths:     []Demand_Path,
	allocator: runtime.Allocator,
	mode:      Demand_Mode,
	facts:     bool,
	reason:    Whole_Reason,
}

// Hint 1: filter over the elements of an array reached by `prefix`.
Split_Kind :: enum u8 {
	None,
	Stream,  // each element's answers, in order
	Collect, // each element's answers collected into one array, then a tail
	Length,  // the count of the elements, or of each element's answers
}

Per_Element_Split :: struct {
	kind:        Split_Kind,
	prefix:      []tape.Step,
	each_demand: Source_Demand,
	has_each:    bool,
	has_tail:    bool,
}

// Hint 2: output built purely from static demanded leaves.
Projection_Shape :: enum u8 {
	None,
	Single, // one leaf
	Stream, // the leaves as separate answers
	Array,  // the leaves in one array
	Object, // the leaves under keys
}

Projection_Field :: struct {
	key:  string, // set for `.Object`
	path: []tape.Step,
	ci:   bool,   // case-insensitive lookup on the first step (unquoted SQL identifiers)
}

Projection_Template :: struct {
	shape:          Projection_Shape,
	omit_absent:    bool, // omit missing leaves (JSONPath semantics) instead of emitting null (jq semantics)
	strict_columns: bool, // fail/fallback on missing column instead of emitting null (SQL default)
	fields:         []Projection_Field,
}

// Hint 3: a filter that evaluates its predicate on `pred_demand` first and builds the whole value only when selected.
Compare_Op :: enum u8 {
	None,
	Eq,
	Ne,
	Lt,
	Le,
	Gt,
	Ge,
}

Simple_Compare :: struct {
	path:           []tape.Step,
	op:             Compare_Op,
	sql_nulls:      bool, // SQL 3-valued NULL semantics (NULL/missing/type-mismatch => false, never JSON_ORDER)
	strict_columns: bool, // fail/fallback on missing column instead of treating as NULL
	ci:             bool, // case-insensitive lookup on the first step
	literal:        Value, // borrowed constant from the program
}

// Direct numeric comparison predicate over tabular text cells (`select(.col | tonumber <op> <num>)`).
Numeric_Pred :: struct {
	field:      string, // borrowed from the program AST
	rhs_i64:    i64,
	rhs_f64:    f64,
	op:         Compare_Op,
	active:     bool,
	rhs_is_int: bool,
}

// Maximum operators in a `Conditional_Whole.pred_ops` compound predicate tree.
MAX_COND_OPS :: 32

// Compound predicate operator evaluated directly on `tape.Document` in `.Conditional_Whole`.
Cond_Op_Kind :: enum u8 {
	None,
	Compare,  // uses `cmp`
	Contains, // string path `cmp.path` contains literal string `cmp.literal`
	Truthy,   // path `cmp.path` is jq-truthy (not null/false/missing)
	And,      // short-circuit `ops[left] && ops[right]`
	Or,       // short-circuit `ops[left] || ops[right]`
	Not,      // `!ops[left]`
}

Cond_Op :: struct {
	kind:  Cond_Op_Kind,
	left:  u16,
	right: u16,
	cmp:   Simple_Compare, // used by .Compare, .Contains (path + literal string), .Truthy (path)
}

Conditional_Whole :: struct {
	active:      bool,
	pred_demand: Source_Demand,
	pred_ops:    []Cond_Op, // post-order predicate (1-element `.Compare` for simple comparisons); root is `pred_ops[len(pred_ops) - 1]`
	num_pred:    Numeric_Pred,
}

// Whether `cw` has a direct tape-level predicate evaluator (`pred_ops`).
conditional_has_fast_pred :: proc "contextless" (cw: ^Conditional_Whole) -> bool {
	return cw != nil && len(cw.pred_ops) > 0
}

// Returns the single comparison when `cw` is a 1-op `.Compare` predicate.
conditional_single_cmp :: #force_inline proc "contextless" (cw: ^Conditional_Whole) -> (^Simple_Compare, bool) {
	if cw != nil && len(cw.pred_ops) == 1 && cw.pred_ops[0].kind == .Compare {
		return &cw.pred_ops[0].cmp, true
	}
	return nil, false
}

// Reverses the direction of an ordering comparison operator (`.Eq`/`.Ne`/`.None` unchanged).
flip_compare_op :: proc "contextless" (op: Compare_Op) -> Compare_Op {
	#partial switch op {
	case .Lt: return .Gt
	case .Le: return .Ge
	case .Gt: return .Lt
	case .Ge: return .Le
	}
	return op
}

// Clones `ops` and each operator's `cmp.path` slice into `allocator` with all-or-nothing OOM cleanup.
@(require_results)
clone_cond_ops :: proc(ops: []Cond_Op, allocator: runtime.Allocator) -> (out: []Cond_Op, err: runtime.Allocator_Error) {
	if len(ops) == 0 {
		return nil, nil
	}
	out = make([]Cond_Op, len(ops), allocator) or_return
	built := 0
	defer if err != nil {
		for j in 0 ..< built {
			delete(out[j].cmp.path, allocator)
		}
		delete(out, allocator)
	}
	for op, i in ops {
		out[i] = op
		out[i].cmp.path = slice.clone(op.cmp.path, allocator) or_return if len(op.cmp.path) > 0 else nil
		built = i + 1
	}
	return out, nil
}

// Moves `cw` into a heap-allocated `^Conditional_Whole` in `allocator`; destroys `cw` on OOM.
@(require_results)
alloc_fold_pred :: proc(cw: Conditional_Whole, allocator: runtime.Allocator) -> (ptr: ^Conditional_Whole, ok: bool) {
	p, err := new_clone(cw, allocator)
	if err != nil {
		tmp := cw
		destroy_conditional_whole(&tmp, allocator)
		return nil, false
	}
	return p, true
}

// Clones `fields` and each field's `path` slice into `allocator` with all-or-nothing OOM cleanup.
@(require_results)
clone_projection_fields :: proc(fields: []Projection_Field, allocator: runtime.Allocator) -> (out: []Projection_Field, err: runtime.Allocator_Error) {
	if len(fields) == 0 {
		return nil, nil
	}
	out = make([]Projection_Field, len(fields), allocator) or_return
	built := 0
	defer if err != nil {
		for j in 0 ..< built {
			delete(out[j].path, allocator)
		}
		delete(out, allocator)
	}
	for f, i in fields {
		cloned := slice.clone(f.path, allocator) or_return if len(f.path) > 0 else nil
		out[i] = {key = f.key, path = cloned, ci = f.ci}
		built = i + 1
	}
	return out, nil
}

// Conjunctive top-level scalar column filter (`col <op> literal`) for columnar RowGroup/RecordBatch pruning.
Column_Pred :: struct {
	column:         string, // borrowed top-level column name
	op:             Compare_Op,
	strict_columns: bool,
	ci:             bool,
	literal:        Value,  // borrowed scalar constant from the program
}

// Single-table grouped/aggregate query over plain top-level columns, eligible
// for fused columnar batch execution (Parquet RowGroups) instead of per-row
// documents. Names are borrowed from the program; `ci` marks an unquoted
// case-insensitive column reference.
Column_Agg_Kind :: enum u8 {
	Count_Star,
	Count,
	Sum,
	Avg,
	Min,
	Max,
}

Column_Agg_Spec :: struct {
	kind:   Column_Agg_Kind,
	column: string, // empty for Count_Star
	ci:     bool,
}

Column_Agg :: struct {
	active:     bool,
	group_cols: []tape.Batch_Col,
	aggs:       []Column_Agg_Spec,
}

// Hint 4: structural fold over a framed record stream or single-document array prefix
// without building intermediate collections.
Fold_Kind :: enum u8 {
	None,
	Count,    // total valid records / elements
	Count_If, // count matching `pred`
	First,    // element 0 (or null if empty)
	Last,     // last element (or null if empty)
	Index,    // element at non-negative `index` (or null if out of range)
	First_If, // first element matching `pred` (early stop; null/absent if none)
	Sum,      // numeric sum over elements or `field_path`
	Avg,      // numeric mean over elements or `field_path`
	Min,      // total-order minimum over scalar elements or `field_path`
	Max,      // total-order maximum over scalar elements or `field_path`
}

Fold_Source :: enum u8 {
	Records,      // framed record stream (jq `-s`, SQL framed `plan`)
	Array_Prefix, // single-doc array reached by `prefix`
}

Fold_Hint :: struct {
	kind:            Fold_Kind,
	source:          Fold_Source,
	has_tail:        bool,                 // true when caller post-processes the total (e.g. SQL `SELECT COUNT(*) AS n`)
	absent_on_empty: bool,                 // `.First_If`: skip emission instead of emitting null when no element matches
	slurp_only:      bool,                 // source is `inputs`, which is populated only when slurping
	prefix:          []tape.Step,          // for `.Array_Prefix`
	field_path:      []tape.Step,          // optional per-element path for `.Sum`/`.Avg`/`.Min`/`.Max` (empty = whole element)
	index:           i64,                  // for `.Index` (`>= 0`)
	pred:            ^Conditional_Whole,   // allocated in `Plan.allocator` only for `.Count_If` / `.First_If`
}

Hints :: struct {
	split:        Per_Element_Split,
	projection:   Projection_Template,
	conditional:  Conditional_Whole,
	fold:         Fold_Hint,
	column_preds: []Column_Pred,
	column_agg:   Column_Agg,
}

// What a program reads of one named auxiliary input source.
Named_Demand :: struct {
	name:            string,
	path:            string, // optional file/URI path declared by `source name = "path"` or `source name = fmt("path")`
	source_file:     string, // optional declaring script path (e.g. included `.sq` file) for relative `path` resolution
	format_hint:     string, // optional format name declared by `source name = csv("path")`
	demand:          Source_Demand,
	is_uri:          bool, // true when `name` came from a quoted file/URI literal in SQL (`FROM 'users.json'`) or a `source` path
	has_max_records: bool, // true when every reference to this source is statically bounded to at most `max_records` rows
	max_records:     u64,
}

Plan :: struct {
	main:       Source_Demand,
	aux:        []Named_Demand,       // external named sources; nil for single-source queries
	embeds:     []Embed_Plan_Summary, // embedded `~<lang>(...)` summaries for `--explain`; nil when unused
	serial_why: []string,             // names of the reasons the program must run on one thread with inputs in order; empty if none
	hints:      Hints,
	allocator:  runtime.Allocator,
}

// Returns the broader of grains `a` and `b` (`.Whole` > `.Keys` > `.Exists`).
@(private)
broader_grain :: #force_inline proc "contextless" (a, b: tape.Grain) -> tape.Grain {
	return a if u8(a) < u8(b) else b
}

// Merges two path limits (0 = unlimited wins; otherwise the larger count).
@(private)
merge_limit :: #force_inline proc "contextless" (a, b: int) -> int {
	if a == 0 || b == 0 {
		return 0
	}
	return max(a, b)
}

@(private)
merge_path_into :: proc "contextless" (paths: []Demand_Path, p: Demand_Path) -> bool {
	for &k in paths {
		if tape.steps_equal(k.steps, p.steps) {
			k.grain = broader_grain(k.grain, p.grain)
			k.limit = merge_limit(k.limit, p.limit)
			return true
		}
	}
	return false
}

// A whole-document demand with `reason`.
whole_demand :: proc "contextless" (facts: bool, reason: Whole_Reason) -> Source_Demand {
	return {mode = .Whole, facts = facts, reason = reason}
}

// Clones each `Demand_Path` step slice in `src` into `allocator` with all-or-nothing OOM cleanup.
@(require_results)
clone_demand_paths :: proc(src: []Demand_Path, allocator: runtime.Allocator) -> (paths: []Demand_Path, err: runtime.Allocator_Error) {
	if len(src) == 0 {
		return nil, nil
	}
	out := make([]Demand_Path, len(src), allocator) or_return
	built := 0
	defer if err != nil {
		for j in 0 ..< built {
			delete(out[j].steps, allocator)
		}
		delete(out, allocator)
	}
	for p, i in src {
		cloned := slice.clone(p.steps, allocator) or_return
		out[i] = {steps = cloned, grain = p.grain, limit = p.limit, attr = p.attr}
		built = i + 1
	}
	return out, nil
}

// Deduplicates `raw` by `(attr, steps)` into `scratch` (dropping empty entries) and clones into `allocator`.
@(require_results)
dedupe_clone_demand_paths :: proc(raw: []Demand_Path, scratch, allocator: runtime.Allocator) -> (paths: []Demand_Path, err: runtime.Allocator_Error) {
	if len(raw) == 0 {
		return nil, nil
	}
	kept := make([dynamic]Demand_Path, 0, len(raw), scratch) or_return
	defer delete(kept)
	for p in raw {
		if len(p.steps) == 0 && len(p.attr) == 0 {
			continue
		}
		dup := false
		for k in kept {
			if k.attr == p.attr && tape.steps_equal(k.steps, p.steps) {
				dup = true
				break
			}
		}
		if !dup {
			append(&kept, p) or_return
		}
	}
	return clone_demand_paths(kept[:], allocator)
}

// Normalizes `paths`, applies cost rules (root whole, all-`All` steps, width caps), and compiles the
// `tape.Demand` trie in `allocator`. Copies step slices into `allocator` so the result outlives `paths`.
finalize_source_demand :: proc(paths: []Demand_Path, facts: bool, allocator: runtime.Allocator) -> Source_Demand {
	if len(paths) == 0 {
		return {mode = .None, facts = facts, allocator = allocator}
	}
	// Deduplicate identical paths and drop any path subsumed by an unlimited `.Whole` prefix.
	kept, kerr := make([dynamic]Demand_Path, 0, len(paths), allocator)
	if kerr != nil {
		return whole_demand(facts, .Too_Wide)
	}
	defer delete(kept)
	for p in paths {
		if len(p.steps) == 0 && p.grain == .Whole && p.limit == 0 {
			return whole_demand(facts, .Identity)
		}
		if !merge_path_into(kept[:], p) {
			if _, aerr := append(&kept, p); aerr != nil {
				return whole_demand(facts, .Too_Wide)
			}
		}
	}
	// Subsumption pass: drop paths whose strict prefix is already kept `.Whole` with no limit.
	n := 0
	outer: for i in 0 ..< len(kept) {
		cand := kept[i]
		for j in 0 ..< len(kept) {
			if i == j {
				continue
			}
			other := kept[j]
			if other.grain == .Whole && other.limit == 0 && len(other.steps) < len(cand.steps) && tape.steps_equal(other.steps, cand.steps[:len(other.steps)]) {
				continue outer
			}
		}
		kept[n] = cand
		n += 1
	}
	norm := kept[:n]
	if len(norm) == 0 {
		return {mode = .None, facts = facts, allocator = allocator}
	}
	if len(norm) > MAX_DEMAND_PATHS {
		return whole_demand(facts, .Too_Wide)
	}
	// Cost rule: if every path consists solely of unbounded `All` steps (e.g. `.[]`, `.[][]`), building whole is cheaper.
	if all_steps_unbounded_all(norm) {
		return whole_demand(facts, .All_Steps_Only)
	}
	// Cost rule: wide shallow fanout (>= 5 1-step leaves directly inside unbounded `[]` without deep pruning)
	// retains most of every flat element plus scanner bookkeeping, so building whole is faster.
	if shallow_all_too_wide(norm) {
		return whole_demand(facts, .Too_Wide)
	}
	return compile_demand_paths(norm, facts, allocator)
}

@(private = "file")
compile_demand_paths :: proc(norm: []Demand_Path, facts: bool, allocator: runtime.Allocator) -> Source_Demand {
	out_paths, err1 := make([]Demand_Path, len(norm), allocator)
	raw_steps, err2 := make([][]tape.Step, len(norm), allocator)
	grains, err3 := make([]tape.Grain, len(norm), allocator)
	limits, err4 := make([]int, len(norm), allocator)
	defer {
		delete(raw_steps, allocator)
		delete(grains, allocator)
		delete(limits, allocator)
	}
	if err1 != nil || err2 != nil || err3 != nil || err4 != nil {
		delete(out_paths, allocator)
		return whole_demand(facts, .Too_Wide)
	}
	for p, i in norm {
		cloned, cerr := slice.clone(p.steps, allocator)
		if cerr != nil {
			for j in 0 ..< i {
				delete(out_paths[j].steps, allocator)
			}
			delete(out_paths, allocator)
			return whole_demand(facts, .Too_Wide)
		}
		out_paths[i] = {steps = cloned, grain = p.grain, limit = p.limit}
		raw_steps[i] = cloned
		grains[i] = p.grain
		limits[i] = p.limit
	}
	d, err := tape.demand_of(raw_steps, grains, limits, facts, allocator)
	if err != nil || len(d.nodes) > MAX_DEMAND_NODES {
		tape.destroy_demand(&d)
		for p in out_paths {
			delete(p.steps, allocator)
		}
		delete(out_paths, allocator)
		return whole_demand(facts, .Too_Wide)
	}
	return {
		mode      = .Partial,
		demand    = d,
		paths     = out_paths,
		facts     = facts,
		allocator = allocator,
	}
}

// Clones a `Source_Demand` into `allocator` (copying path steps directly when already normalized `.Partial`).
clone_source_demand :: proc(src: Source_Demand, allocator: runtime.Allocator) -> Source_Demand {
	if src.mode == .Partial {
		if len(src.paths) == 0 {
			return {mode = .None, facts = src.facts, allocator = allocator}
		}
		return compile_demand_paths(src.paths, src.facts, allocator)
	}
	return {mode = src.mode, facts = src.facts, reason = src.reason, allocator = allocator}
}

destroy_demand_paths :: proc(paths: []Demand_Path, allocator: runtime.Allocator) {
	for p in paths {
		delete(p.steps, allocator)
	}
	delete(paths, allocator)
}

destroy_source_demand :: proc(s: ^Source_Demand) {
	tape.destroy_demand(&s.demand)
	destroy_demand_paths(s.paths, s.allocator)
	s^ = {}
}

@(private = "file")
destroy_aux :: proc(p: ^Plan, alloc: runtime.Allocator) {
	for &a in p.aux {
		delete(a.name, alloc)
		delete(a.path, alloc)
		delete(a.source_file, alloc)
		delete(a.format_hint, alloc)
		destroy_source_demand(&a.demand)
	}
	delete(p.aux, alloc)
	p.aux = nil
}

destroy_conditional_whole :: proc(cw: ^Conditional_Whole, alloc: runtime.Allocator) {
	destroy_source_demand(&cw.pred_demand)
	for op in cw.pred_ops {
		delete(op.cmp.path, alloc)
	}
	delete(cw.pred_ops, alloc)
	cw^ = {}
}

destroy_plan :: proc(p: ^Plan) {
	if p == nil {
		return
	}
	destroy_source_demand(&p.main)
	delete(p.serial_why, p.allocator)
	destroy_aux(p, p.allocator)
	for &e in p.embeds {
		destroy_embed_plan_summary(&e, p.allocator)
	}
	delete(p.embeds, p.allocator)
	delete(p.hints.split.prefix, p.allocator)
	destroy_source_demand(&p.hints.split.each_demand)
	for f in p.hints.projection.fields {
		delete(f.path, p.allocator)
	}
	delete(p.hints.projection.fields, p.allocator)
	destroy_conditional_whole(&p.hints.conditional, p.allocator)
	delete(p.hints.fold.prefix, p.allocator)
	delete(p.hints.fold.field_path, p.allocator)
	if p.hints.fold.pred != nil {
		destroy_conditional_whole(p.hints.fold.pred, p.allocator)
		free(p.hints.fold.pred, p.allocator)
	}
	delete(p.hints.column_preds, p.allocator)
	delete(p.hints.column_agg.group_cols, p.allocator)
	delete(p.hints.column_agg.aggs, p.allocator)
	p^ = {}
}

// Looks up the `Named_Demand` recorded for auxiliary source `name`, returning `(nil, false)` if absent.
aux_named_for :: proc "contextless" (p: ^Plan, name: string) -> (^Named_Demand, bool) {
	if p == nil || name == "" {
		return nil, false
	}
	for &a in p.aux {
		if a.name == name {
			return &a, true
		}
	}
	return nil, false
}

// Installs `entries` into `p.aux` using `p.allocator`, which the caller sets first, freeing any previous `p.aux`.
// The names are cloned and each demand is moved: on success the plan owns the demands, on failure the caller still does
// and `p.aux` is nil. `entries` must not alias `p.aux`.
set_aux_demands :: proc(p: ^Plan, entries: []Named_Demand) -> runtime.Allocator_Error {
	if p == nil {
		return nil
	}
	alloc := p.allocator
	destroy_aux(p, alloc)
	if len(entries) == 0 {
		return nil
	}
	out := make([]Named_Demand, len(entries), alloc) or_return
	for e, i in entries {
		name_copy, nerr := strings.clone(e.name, alloc)
		path_copy: string
		perr: runtime.Allocator_Error
		if nerr == nil && len(e.path) > 0 {
			path_copy, perr = strings.clone(e.path, alloc)
		}
		src_copy: string
		serr: runtime.Allocator_Error
		if nerr == nil && perr == nil && len(e.source_file) > 0 {
			src_copy, serr = strings.clone(e.source_file, alloc)
		}
		fmt_copy: string
		ferr: runtime.Allocator_Error
		if nerr == nil && perr == nil && serr == nil && len(e.format_hint) > 0 {
			fmt_copy, ferr = strings.clone(e.format_hint, alloc)
		}
		if nerr != nil || perr != nil || serr != nil || ferr != nil {
			delete(name_copy, alloc)
			delete(path_copy, alloc)
			delete(src_copy, alloc)
			delete(fmt_copy, alloc)
			for j in 0 ..< i {
				delete(out[j].name, alloc)
				delete(out[j].path, alloc)
				delete(out[j].source_file, alloc)
				delete(out[j].format_hint, alloc)
			}
			delete(out, alloc)
			return nerr if nerr != nil else (perr if perr != nil else (serr if serr != nil else ferr))
		}
		out[i] = {
			name            = name_copy,
			path            = path_copy,
			source_file     = src_copy,
			format_hint     = fmt_copy,
			demand          = e.demand,
			is_uri          = e.is_uri,
			has_max_records = e.has_max_records,
			max_records     = e.max_records,
		}
	}
	p.aux = out
	return nil
}

@(private = "file")
all_steps_unbounded_all :: proc "contextless" (paths: []Demand_Path) -> bool {
	for p in paths {
		if len(p.steps) == 0 || p.limit > 0 {
			return false
		}
		for s in p.steps {
			all, is_all := s.(tape.All)
			if !is_all || all.limit > 0 {
				return false
			}
		}
	}
	return true
}

// Whether every path visits all elements through an unbounded `All` and fans out across >= 5 shallow leaves at
// depth <= 1 past the last `All`, with no `.Keys` subtree skipping, bounds, or descents.
@(private = "file")
shallow_all_too_wide :: proc "contextless" (paths: []Demand_Path) -> bool {
	if len(paths) < 5 {
		return false
	}
	for p in paths {
		if p.limit > 0 || p.grain != .Whole {
			return false
		}
		last_all := -1
		for s, i in p.steps {
			if _, is_descend := s.(tape.Descend); is_descend {
				return false
			}
			if all, is_all := s.(tape.All); is_all {
				if all.limit > 0 {
					return false
				}
				last_all = i
			}
		}
		if last_all < 0 || len(p.steps) - 1 - last_all > 1 {
			return false
		}
	}
	return true
}
