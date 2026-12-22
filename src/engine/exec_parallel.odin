package engine

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/query"

// Parallel execution worker lifecycle helpers and `.Files_Parallel` worker dispatch.
// Preserves deterministic output order, per-worker allocator/scratch locking, and OOM checks.

@(private)
release_wctx :: proc(wctx_slot: ^rawptr, idx: int, opts: ^Exec_Options) {
	if wctx_slot^ == nil { return }
	wctx := wctx_slot^
	wctx_slot^ = nil
	if opts != nil && opts.workers.fini != nil {
		opts.workers.fini(opts.eval_ctx, idx, wctx)
	}
}

@(private)
merge_wctx :: proc(wctx_slot: ^rawptr, idx: int, opts: ^Exec_Options) -> Exec_Error {
	if wctx_slot^ == nil { return .None }
	wctx := wctx_slot^
	wctx_slot^ = nil
	merr := opts.workers.merge(opts.eval_ctx, idx, wctx) if opts.workers.merge != nil else Exec_Error.None
	if opts.workers.fini != nil {
		opts.workers.fini(opts.eval_ctx, idx, wctx)
	}
	return merr
}

@(private)
handoff_worker_ctx :: proc(wctx_slot: ^rawptr, widx_slot: ^int, idx: int, wctx: rawptr, has_wctx: bool, workers: Worker_Hooks, eval_ctx: rawptr) {
	if !has_wctx { return }
	if workers.merge != nil {
		wctx_slot^ = wctx
		if widx_slot != nil { widx_slot^ = idx }
	} else if workers.fini != nil {
		workers.fini(eval_ctx, idx, wctx)
	}
}

// Parallel multi-file execution with locked shared allocator/scratch and deterministic file output order.
@(private)
execute_files_parallel :: proc(
	plan: ^query.Plan,
	files: []File_Input,
	r_opts: Route_Options,
	opts: Exec_Options,
	runner: ^tape.Runner,
	alloc: runtime.Allocator,
) -> Exec_Result {
	slots, serr := coarse_slots_make(len(files), alloc, {})
	if serr != nil {
		return {err = .No_Memory, read_err = serr}
	}
	defer coarse_slots_destroy(slots, alloc)

	file_res, rerr := make([]Exec_Result, len(files), alloc)
	if rerr != nil {
		return {err = .No_Memory, read_err = rerr}
	}
	defer delete(file_res, alloc)

	file_stats: []Exec_Stats
	if opts.stats != nil {
		fserr: runtime.Allocator_Error
		file_stats, fserr = make([]Exec_Stats, len(files), alloc)
		if fserr != nil {
			return {err = .No_Memory, read_err = fserr}
		}
	}
	defer if file_stats != nil {
		delete(file_stats, alloc)
	}

	File_Job :: struct {
		plan:           ^query.Plan,
		files:          []File_Input,
		route_opts:     Route_Options,
		opts:           Exec_Options,
		slots:          []Coarse_Chunk_Slot,
		file_res:       []Exec_Result,
		file_stats:     []Exec_Stats,
		alloc_wrap:     hook.Locked_Allocator,
		scratch_wrap:   hook.Locked_Allocator,
		locked_scratch: runtime.Allocator,
	}

	job := File_Job{
		plan       = plan,
		files      = files,
		route_opts = r_opts,
		opts       = opts,
		slots      = slots,
		file_res   = file_res,
		file_stats = file_stats,
	}
	hook.locked_allocator_init(&job.alloc_wrap, alloc)
	job.locked_scratch = locked_scratch_init(&job.alloc_wrap, &job.scratch_wrap, opts.read.scratch)

	run_file :: proc(arg: rawptr, k: int) {
		j := (^File_Job)(arg)
		if exec_cancelled(j.opts.cancel) {
			j.file_res[k] = {err = .Stopped}
			return
		}
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		sb := &j.slots[k]
		coarse_chunk_slot_init_alloc(sb, lalloc)

		has_wctx := j.opts.workers.init != nil
		wctx := j.opts.workers.init(j.opts.eval_ctx, k, lalloc) if has_wctx else j.opts.eval_ctx
		defer handoff_worker_ctx(&sb.wctx, &sb.wctx_idx, k, wctx, has_wctx, j.opts.workers, j.opts.eval_ctx)

		f := j.files[k]
		f_route := j.route_opts
		f_route.file_count, f_route.runner, f_route.serial_eval_ctx, f_route.input_bytes = 1, nil, false, len(f.src)
		dec := decide(j.plan, f.spec, f.framing, f_route)

		f_opts := j.opts
		f_opts.runner, f_opts.read.runner, f_opts.workers = nil, nil, {}
		f_opts.eval_ctx, f_opts.file_index, f_opts.file_path, f_opts.allocator = wctx, k, f.path, lalloc
		if f_opts.eval_each_ctx == j.opts.eval_ctx {
			f_opts.eval_each_ctx = wctx
		}
		f_opts.stats = &j.file_stats[k] if len(j.file_stats) > 0 else nil
		if j.locked_scratch.procedure != nil {
			f_opts.read.scratch = j.locked_scratch
		}
		ec := Coarse_Emit_Ctx{slot = sb, coalesce = false}
		f_opts.emit = Emitter{fn = coarse_emit_fn, data = &ec}

		f_res := execute(j.plan, &dec, f.src, f_opts)
		if sb.err == .No_Memory {
			f_res.err, f_res.read_err = .No_Memory, sb.read_err
		}
		j.file_res[k] = f_res
	}

	tape.fan_each(runner, len(files), run_file, &job)
	defer if opts.workers.merge != nil {
		release_coarse_slot_workers(slots, &job.opts)
	}

	total: Exec_Result
	for &sb, k in slots {
		f_res := file_res[k]
		if opts.stats != nil {
			stats_merge(opts.stats, file_stats[k])
		}
		if sb.err == .No_Memory || f_res.err == .No_Memory {
			if k + 1 < len(slots) { notify_worker_fallback(&job.opts, k + 1, 0) }
			total.err = .No_Memory
			total.err_file_index = k
			total.read_err = sb.read_err if sb.read_err != nil else f_res.read_err
			return total
		}
		total.tainted ||= f_res.tainted
		total.reran_whole ||= f_res.reran_whole
		before_emitted := total.emitted
		if !emit_coarse_slot_buf(&sb, false, opts.emit, &total) {
			if k + 1 < len(slots) { notify_worker_fallback(&job.opts, k + 1, 0) }
			total.err_file_index = k
			return total
		}
		total.emitted = before_emitted + f_res.emitted
		total.records += f_res.records
		total.bad_records += f_res.bad_records
		if f_res.has_last {
			total.has_last = true
			total.last_falsy = f_res.last_falsy
		}
		if f_res.err != .None {
			if k + 1 < len(slots) { notify_worker_fallback(&job.opts, k + 1, 0) }
			total.err, total.err_file_index, total.read_err, total.write_err = f_res.err, k, f_res.read_err, f_res.write_err
			return total
		}
		if opts.workers.merge != nil {
			if merr := merge_coarse_slot_worker(&sb, &job.opts); merr != .None {
				if k + 1 < len(slots) { notify_worker_fallback(&job.opts, k + 1, 0) }
				total.err = merr
				total.err_file_index = k
				return total
			}
		}
	}
	return total
}
