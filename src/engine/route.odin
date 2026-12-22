package engine

import "stury:formats/xml"
import "stury:lib/core/tape"
import "stury:lib/query"

// Query contract router: combines frontend `query.Plan` (source demand, serial flags, hints),
// format capabilities from the engine registry, input framing, and runtime options to pick
// the execution route and record reasons for `--explain`.

SPINE_PARALLEL_FROM :: tape.PARALLEL_FROM
RECORDS_PARALLEL_FROM :: tape.PARALLEL_RECORDS_FROM
COLUMNAR_PARALLEL_FROM :: 32 * 1024

Route_Kind :: enum u8 {
	Whole,
	Scan,
	Records_Serial,
	Records_Parallel,
	Spine_Parallel,
	Projection_Direct,
	Conditional_Whole,
	Fold,
	Files_Parallel,
	Unsupported,
}

Route_Why :: enum u8 {
	Edit_Needs_Layout,
	Format_No_Scan,
	All_Unbounded,
	Serial_Program,
	Eval_Ctx_Serial,
	Dups_Need_Build,
	Force_Whole,
	Facts_Need_Scan,
	Facts_Need_Whole,
	Slurp_Whole,
	Raw_Lines,
	Demand_Whole,
	Demand_None,
	Where_Needs_Evaluator,
	No_Runner,
	Input_Too_Small,
	Partial_Demand,
	Projection_Direct_Hit,
	Conditional_Whole_Hit,
	Fold_Hit,
	Spine_Split_Hit,
	Records_Framing,
	Parallel_Worker_Pool,
	Many_Files,
	Unknown_Spec,
	Hint_No_Eval_Each,
	Hint_No_Eval_Each_Count,
	Hint_No_Emit_Total,
	Hint_No_Spine_Collect,
	Hint_No_Eval_Pred,
}

Route_Whys :: bit_set[Route_Why; u32]

Avail_Callback :: enum u8 {
	Specified,       // sentinel: `{}` means unspecified/assume all (keeps pure routing tests working)
	Eval_Each,       // Exec_Options.eval_each
	Eval_Each_Count, // Exec_Options.eval_each_count
	Emit_Total,      // Exec_Options.emit_total
	Spine_Collect,   // Exec_Options.spine_collect or compact collect
	Eval_Pred,       // Exec_Options.pred_eval
}

Avail_Callbacks :: bit_set[Avail_Callback; u8]

AVAIL_EVAL_ONLY :: Avail_Callbacks{.Specified}

@(private = "file")
has_cb :: #force_inline proc "contextless" (avail: Avail_Callbacks, cb: Avail_Callback) -> bool {
	return .Specified not_in avail || cb in avail
}

Route_Options :: struct {
	runner:                    ^tape.Runner,
	where_mode:                bool,
	in_place:                  bool,
	edit:                      bool,
	fmt:                       bool,
	comments_out:              bool,
	facts:                     bool,
	force_whole:               bool,
	slurp:                     bool,
	raw_input:                 bool,
	null_input:                bool,
	serial_eval_ctx:           bool, // true when caller passes stateful `eval_ctx` without per-worker hooks
	dups:                      tape.Duplicates,
	file_count:                int,
	input_bytes:               int,
	allow_rerun_whole:         bool, // opt-in caller rerun if scan taints before any emit
	disable_projection_direct: bool,
	disable_fold:              bool,
	avail_callbacks:           Avail_Callbacks,
}

Decision :: struct {
	kind:          Route_Kind,
	whys:          Route_Whys,
	primary_why:   Route_Why,
	spec:          Spec,
	entry:         Format_Entry,
	framing:       Framing,
	keep_facts:   bool,
	keep_origins: bool,
	demand_mode:  query.Demand_Mode,
	parallel:     bool,
	rerun_safe:   bool,
	slurp:        bool,
}

// True when `dups` requires full container builds instead of partial scan / path reads.
@(private)
dups_needs_build :: proc "contextless" (entry: Format_Entry, dups: tape.Duplicates) -> bool {
	return !tape.path_dups(entry.format, {dups = dups})
}

// Picks the execution `Route_Kind` and records reasons for `--explain`.
decide :: proc(plan: ^query.Plan, spec: Spec, framing := Framing.Single, opts := Route_Options{}) -> Decision {
	entry, ok := entry_of_spec(spec)
	if !ok {
		return {
			kind        = .Unsupported,
			whys        = {.Unknown_Spec},
			primary_why = .Unknown_Spec,
			spec        = spec,
			framing     = framing,
		}
	}
	main := plan.main if plan != nil else query.whole_demand(false, .Identity)
	keep_facts := opts.comments_out || opts.facts || main.facts
	_, has_runner := tape.runner_ready(opts.runner)
	serial_blocked := plan != nil && len(plan.serial_why) > 0
	parallel_eval_blocked := serial_blocked || opts.serial_eval_ctx
	dups_build := dups_needs_build(entry, opts.dups)

	d := Decision {
		spec         = entry.spec,
		entry        = entry,
		framing      = framing,
		keep_facts   = keep_facts,
		keep_origins = opts.where_mode,
		demand_mode  = main.mode,
		rerun_safe   = opts.allow_rerun_whole,
		slurp        = opts.slurp,
	}

	if keep_facts {
		if entry.supports_scan {
			d.whys += {.Facts_Need_Scan}
		} else {
			d.whys += {.Facts_Need_Whole}
		}
	}
	if !entry.supports_scan {
		d.whys += {.Format_No_Scan}
	}
	if opts.where_mode {
		d.whys += {.Where_Needs_Evaluator}
	}
	if serial_blocked {
		d.whys += {.Serial_Program}
	}
	if opts.serial_eval_ctx {
		d.whys += {.Eval_Ctx_Serial}
	}
	if dups_build {
		d.whys += {.Dups_Need_Build}
		d.demand_mode = .Whole
	}
	if !has_runner {
		d.whys += {.No_Runner}
	}
	if main.mode == .Whole {
		if main.reason == .All_Steps_Only {
			d.whys += {.All_Unbounded}
		} else {
			d.whys += {.Demand_Whole}
		}
	} else if main.mode == .Partial {
		d.whys += {.Partial_Demand}
	} else {
		d.whys += {.Demand_None}
	}

	// 1. In-place edits / fmt / edit always require full document layout.
	if opts.edit || opts.fmt || opts.in_place {
		d.kind = .Whole
		d.demand_mode = .Whole
		d.keep_facts = true
		d.whys += {.Edit_Needs_Layout}
		d.primary_why = .Edit_Needs_Layout
		return d
	}

	// 2. Explicit whole-document override: single docs become `.Whole`; framed records keep framing and build whole per record.
	if opts.force_whole {
		d.demand_mode = .Whole
		d.whys += {.Force_Whole}
		if framing == .Single && opts.file_count <= 1 {
			d.kind = .Whole
			d.primary_why = .Force_Whole
			return d
		}
	}

	// 3. Whole-input ingestion modes (`-s`, `-R`, `-n`).
	if opts.slurp {
		if opts.file_count <= 1 && try_decide_fold(&d, plan, entry, framing, has_runner, opts, serial_blocked, dups_build, .Records) {
			return d
		}
		d.kind = .Whole
		d.demand_mode = .Whole
		d.whys += {.Slurp_Whole}
		d.primary_why = .Slurp_Whole
		return d
	}
	if opts.raw_input {
		d.kind = .Whole
		d.whys += {.Raw_Lines}
		d.primary_why = .Raw_Lines
		return d
	}
	if opts.null_input {
		d.kind = .Whole
		d.whys += {.Demand_None}
		d.primary_why = .Demand_None
		return d
	}

	// 4. Multi-file fan-out across worker pool when program and eval context have no serial blockers.
	if opts.file_count > 1 {
		d.whys += {.Many_Files}
		if has_runner && !parallel_eval_blocked {
			d.kind = .Files_Parallel
			d.parallel = true
			d.whys += {.Parallel_Worker_Pool}
			d.primary_why = .Many_Files
			return d
		}
	}

	// 5. Evaluate hints from `query.Plan` when available and whole builds are not forced.
	if plan != nil && !opts.force_whole && !dups_build {
		// Direct leaf/column projection without invoking the evaluator.
		if can_use_projection_direct(plan, entry, opts) && !(.Clark_Namespaces in entry.caps && xml_demand_has_clark(main)) {
			d.kind = .Projection_Direct
			min_par, can_par_fr := parallel_framing_min_bytes(entry, framing)
			d.parallel = can_par_fr && has_runner && !opts.serial_eval_ctx && (opts.input_bytes == 0 || opts.input_bytes >= min_par)
			if d.parallel {
				d.whys += {.Parallel_Worker_Pool}
			}
			d.whys += {.Projection_Direct_Hit}
			d.primary_why = .Projection_Direct_Hit
			return d
		}

		// Structural fold over framed record streams without building intermediate collections.
		if try_decide_fold(&d, plan, entry, framing, has_runner, opts, serial_blocked, dups_build, .Records) {
			return d
		}

		// Conditional whole: scan predicate demand first, build whole only on match.
		if can_use_conditional_whole(plan, entry, framing, opts, serial_blocked, &d.whys) {
			d.kind = .Conditional_Whole
			_, can_par_fr := parallel_framing_min_bytes(entry, framing)
			cond_par_fmt := (framing == .Lines || framing == .Seq) && can_par_fr
			d.parallel = cond_par_fmt &&
				has_runner &&
				!opts.serial_eval_ctx &&
				(opts.input_bytes == 0 || opts.input_bytes >= RECORDS_PARALLEL_FROM)
			if d.parallel {
				d.whys += {.Parallel_Worker_Pool}
			}
			d.whys += {.Conditional_Whole_Hit}
			d.primary_why = .Conditional_Whole_Hit
			return d
		}
	}

	// 6. Framed record streams (Lines / Seq / Elements / Members / Concatenated).
	// DSV `records_scan` refuses `dups == .All`, so DSV + `.All` builds the whole table via `.Whole`.
	if framing != .Single {
		if .Tabular_Header in entry.caps && opts.dups == .All {
			d.kind = .Whole
			d.demand_mode = .Whole
			d.primary_why = .Force_Whole if opts.force_whole else .Dups_Need_Build
			return d
		}
		d.whys += {.Records_Framing}
		min_par_bytes, can_par_fr := parallel_framing_min_bytes(entry, framing)
		records_eligible := can_par_fr &&
			has_runner &&
			!serial_blocked &&
			(opts.input_bytes == 0 || opts.input_bytes >= min_par_bytes)
		can_parallel_recs := records_eligible && !opts.serial_eval_ctx
		if can_parallel_recs {
			d.kind = .Records_Parallel
			d.parallel = true
			d.whys += {.Parallel_Worker_Pool}
			d.primary_why = .Force_Whole if opts.force_whole else .Parallel_Worker_Pool
		} else {
			if !has_runner || parallel_eval_blocked {
				// Reason already recorded in `whys`.
			} else if can_par_fr && opts.input_bytes > 0 && opts.input_bytes < min_par_bytes {
				d.whys += {.Input_Too_Small}
			}
			d.kind = .Records_Serial
			if opts.force_whole {
				d.primary_why = .Force_Whole
			} else if dups_build {
				d.primary_why = .Dups_Need_Build
			} else if records_eligible && opts.serial_eval_ctx {
				d.primary_why = .Eval_Ctx_Serial
			} else {
				d.primary_why = .Records_Framing
			}
		}
		if !entry.supports_scan || dups_build {
			d.demand_mode = .Whole
		}
		return d
	}

	// 7. Per-element spine split over array elements in a single JSON/CBOR document.
	if plan != nil && !opts.force_whole && !dups_build && can_use_spine_parallel(plan, entry, has_runner, parallel_eval_blocked, opts, &d.whys) {
		d.kind = .Spine_Parallel
		d.parallel = true
		d.whys += {.Spine_Split_Hit, .Parallel_Worker_Pool}
		d.primary_why = .Spine_Split_Hit
		return d
	}

	// 7b. Single-document array-prefix structural fold when spine split did not apply.
	if try_decide_fold(&d, plan, entry, framing, has_runner, opts, serial_blocked, dups_build, .Array_Prefix) {
		return d
	}

	// 8. Single-document Scan vs Whole.
	if !entry.supports_scan || (.Clark_Namespaces in entry.caps && xml_demand_has_clark(main)) {
		d.kind = .Whole
		d.demand_mode = .Whole
		d.whys += {.Format_No_Scan}
		d.primary_why = .Format_No_Scan
		return d
	}
	if dups_build {
		d.kind = .Whole
		d.demand_mode = .Whole
		d.primary_why = .Dups_Need_Build
		return d
	}
	if main.mode == .Partial {
		d.kind = .Scan
		d.primary_why = .Facts_Need_Scan if keep_facts else .Partial_Demand
		return d
	}
	if main.mode == .None {
		d.kind = .Scan
		d.primary_why = .Demand_None
		return d
	}
	d.kind = .Whole
	d.demand_mode = .Whole
	d.primary_why = .All_Unbounded if main.reason == .All_Steps_Only else .Demand_Whole
	return d
}

@(private = "file")
can_use_projection_direct :: proc "contextless" (plan: ^query.Plan, entry: Format_Entry, opts: Route_Options) -> bool {
	if opts.disable_projection_direct {
		return false
	}
	pr := &plan.hints.projection
	if pr.shape == .None || len(pr.fields) == 0 {
		return false
	}
	if !entry.supports_scan || entry.groups_dups || opts.dups == .Group || opts.where_mode || opts.comments_out || opts.facts || len(plan.serial_why) > 0 {
		return false
	}
	if pr.shape == .Object {
		for i in 0 ..< len(pr.fields) {
			for j in i + 1 ..< len(pr.fields) {
				if pr.fields[i].key == pr.fields[j].key {
					return false
				}
			}
		}
	}
	return true
}

@(private = "file")
parallel_framing_min_bytes :: proc "contextless" (entry: Format_Entry, framing: Framing) -> (int, bool) {
	#partial switch framing {
	case .Lines:    return RECORDS_PARALLEL_FROM, .Parallel_Lines in entry.caps
	case .Seq:      return RECORDS_PARALLEL_FROM, .Parallel_Seq in entry.caps
	case .Elements: return COLUMNAR_PARALLEL_FROM, .Parallel_Elements in entry.caps
	}
	return 0, false
}

// True when any XML demand path uses Clark notation (`{uri}local`), which requires a built document for namespace resolution.
@(private = "file")
xml_demand_has_clark :: proc "contextless" (main: query.Source_Demand) -> bool {
	for p in main.paths {
		if xml.expanded_step(p.steps) {
			return true
		}
	}
	return false
}

@(private = "file")
can_use_conditional_whole :: proc "contextless" (plan: ^query.Plan, entry: Format_Entry, framing: Framing, opts: Route_Options, serial_blocked: bool, whys: ^Route_Whys) -> bool {
	if framing != .Single && (.Columnar_Buffered_Write in entry.caps || .Container_Records in entry.caps) {
		return false
	}
	cw := &plan.hints.conditional
	if !cw.active || !entry.supports_scan || opts.dups == .Group || serial_blocked || opts.where_mode || opts.comments_out || opts.facts {
		return false
	}
	if cw.pred_demand.mode != .Partial || (.Clark_Namespaces in entry.caps && xml_demand_has_clark(cw.pred_demand)) {
		return false
	}
	if !query.conditional_has_fast_pred(cw) && !has_cb(opts.avail_callbacks, .Eval_Pred) {
		whys^ += {.Hint_No_Eval_Pred}
		return false
	}
	return true
}

// A record-path prefix step the executors can walk to their records container: `Name` or a non-negative
// `Index`. `Slice` is rejected even when bounded and non-negative because `exec_parallel_spine` and
// `exec_fold` open the prefix through `open_framed_records` (`tape.records_path_refused`), whose framing
// (`build.frame_take`/`frame_object`) and held/tree path walkers only walk `Name`/`Index`. Accepting a
// `Slice` here would route to `Bad_Option{"path"}` (fold) or an immediate whole fallback (spine). To
// support it, those shared record-path walkers would first need to select an array's children range
// as the records source and the executors would need to account for the sliced record span.
@(private = "file")
prefix_step_is_static_nonneg :: proc "contextless" (step: tape.Step) -> bool {
	#partial switch s in step {
	case tape.Name:
		return true
	case tape.Index:
		return s >= 0
	case:
		return false
	}
}

@(private = "file")
prefix_is_static_nonneg :: proc "contextless" (prefix: []tape.Step) -> bool {
	for step in prefix {
		if !prefix_step_is_static_nonneg(step) {
			return false
		}
	}
	return true
}

@(private = "file")
try_decide_fold :: proc "contextless" (
	d: ^Decision,
	plan: ^query.Plan,
	entry: Format_Entry,
	framing: Framing,
	has_runner: bool,
	opts: Route_Options,
	serial_blocked, dups_build: bool,
	want_source: query.Fold_Source,
) -> bool {
	if plan == nil {
		return false
	}
	fold := &plan.hints.fold
	root_array := want_source == .Array_Prefix && fold.source == .Records &&
		len(fold.prefix) == 0 && framing == .Single && !opts.slurp
	slurp_records := want_source == .Records && fold.source == .Array_Prefix &&
		len(fold.prefix) == 0 && opts.slurp && framing != .Single
	if fold.source != want_source && !root_array && !slurp_records {
		return false
	}
	if !can_use_fold(plan, entry, framing, opts, serial_blocked, dups_build, &d.whys, root_array = root_array, slurp_records = slurp_records) {
		return false
	}
	d.kind = .Fold
	d.parallel = fold_can_parallel(fold, entry, framing, has_runner, opts, slurp_records = slurp_records)
	if d.parallel {
		d.whys += {.Parallel_Worker_Pool}
	}
	d.whys += {.Fold_Hit}
	d.primary_why = .Fold_Hit
	return true
}

@(private = "file")
fold_can_parallel :: proc "contextless" (
	fold: ^query.Fold_Hint,
	entry: Format_Entry,
	framing: Framing,
	has_runner: bool,
	opts: Route_Options,
	slurp_records := false,
) -> bool {
	if (fold.source != .Records && !slurp_records) || (fold.kind != .Count && fold.kind != .Count_If) {
		return false
	}
	_, can_par_fr := parallel_framing_min_bytes(entry, framing)
	return (framing == .Lines || framing == .Seq) &&
		can_par_fr &&
		.Tabular_Header not_in entry.caps &&
		has_runner &&
		!opts.serial_eval_ctx &&
		(opts.input_bytes == 0 || opts.input_bytes >= RECORDS_PARALLEL_FROM)
}

@(private = "file")
can_use_fold :: proc "contextless" (
	plan: ^query.Plan,
	entry: Format_Entry,
	framing: Framing,
	opts: Route_Options,
	serial_blocked, dups_build: bool,
	whys: ^Route_Whys,
	root_array := false,
	slurp_records := false,
) -> bool {
	fold := &plan.hints.fold
	if fold.kind == .None || opts.disable_fold || opts.dups == .Group || opts.where_mode || opts.facts || opts.comments_out || serial_blocked || opts.force_whole || dups_build {
		return false
	}
	if fold.slurp_only && !opts.slurp {
		return false
	}
	if opts.dups == .First && (.Tabular_Header in entry.caps || .Columnar_Buffered_Write in entry.caps) {
		return false
	}
	switch fold.source {
	case .Records:
		if framing == .Single && !root_array {
			return false
		}
	case .Array_Prefix:
		if slurp_records {
			if framing == .Single {
				return false
			}
		} else if framing != .Single || !prefix_is_static_nonneg(fold.prefix) {
			return false
		}
	}
	if len(fold.field_path) > 0 && !prefix_is_static_nonneg(fold.field_path) {
		return false
	}
	if fold.kind == .Count_If || fold.kind == .First_If {
		if opts.dups == .First || fold.pred == nil {
			return false
		}
		if fold.kind == .Count_If {
			if !entry.supports_scan || fold.pred.pred_demand.mode != .Partial {
				return false
			}
			// Preserve columnar RowGroup pruning + batch aggregation when `column_agg` applies.
			if .Parallel_Elements in entry.caps && framing == .Elements && plan.hints.column_agg.active {
				return false
			}
		}
		if .Clark_Namespaces in entry.caps && xml_demand_has_clark(fold.pred.pred_demand) {
			return false
		}
		if !query.conditional_has_fast_pred(fold.pred) && !has_cb(opts.avail_callbacks, .Eval_Pred) {
			whys^ += {.Hint_No_Eval_Pred}
			return false
		}
	}
	#partial switch fold.kind {
	case .Count, .Count_If:
		if !has_cb(opts.avail_callbacks, .Emit_Total) {
			whys^ += {.Hint_No_Emit_Total}
			return false
		}
	case .First, .Last, .Index, .First_If:
		if fold.kind != .First_If && opts.dups == .First && (framing == .Members || .Cross_Record_Refs in entry.caps) {
			return false
		}
		if !has_cb(opts.avail_callbacks, .Eval_Each) {
			whys^ += {.Hint_No_Eval_Each}
			return false
		}
	case .Sum, .Avg, .Min, .Max:
		if opts.dups == .First || opts.disable_projection_direct {
			return false
		}
	}
	return true
}

@(private = "file")
can_use_spine_parallel :: proc "contextless" (plan: ^query.Plan, entry: Format_Entry, has_runner, parallel_blocked: bool, opts: Route_Options, whys: ^Route_Whys) -> bool {
	if opts.where_mode {
		return false
	}
	sp := &plan.hints.split
	if sp.kind != .Stream && sp.kind != .Collect && sp.kind != .Length {
		return false
	}
	if .Spine_Parallel not_in entry.caps || !prefix_is_static_nonneg(sp.prefix) {
		return false
	}
	missing: Route_Whys
	#partial switch sp.kind {
	case .Stream:
		if !has_cb(opts.avail_callbacks, .Eval_Each) {
			missing += {.Hint_No_Eval_Each}
		}
	case .Collect:
		if !has_cb(opts.avail_callbacks, .Eval_Each) {
			missing += {.Hint_No_Eval_Each}
		}
		if !has_cb(opts.avail_callbacks, .Spine_Collect) {
			missing += {.Hint_No_Spine_Collect}
		}
	case .Length:
		if sp.has_each && !has_cb(opts.avail_callbacks, .Eval_Each_Count) {
			missing += {.Hint_No_Eval_Each_Count}
		}
		if !has_cb(opts.avail_callbacks, .Emit_Total) {
			missing += {.Hint_No_Emit_Total}
		}
	}
	if missing != {} {
		whys^ += missing
		return false
	}
	if !has_runner || parallel_blocked {
		return false
	}
	if opts.input_bytes > 0 && opts.input_bytes < SPINE_PARALLEL_FROM {
		return false
	}
	return true
}
