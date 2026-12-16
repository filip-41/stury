package engine

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/query"

// Parallel execution slot buffers and `.Files_Parallel` worker dispatch.
// Preserves deterministic output order, per-worker allocator/scratch locking, and OOM checks.

@(private)
Slot_Buffer :: struct #align(tape.CACHE_LINE) {
	chunks:      [dynamic]u8,
	offs:        [dynamic]int,
	lens:        [dynamic]int,
	wctx:        rawptr,
	read_err:    tape.Error,
	res:         Exec_Result,
	err:         Exec_Error,
	need_serial: bool,
}

@(private)
slot_buffer_destroy :: proc(sb: ^Slot_Buffer) {
	delete(sb.chunks)
	delete(sb.offs)
	delete(sb.lens)
}

@(private)
slot_buffer_init_alloc :: proc(sb: ^Slot_Buffer, a: runtime.Allocator) {
	sb.chunks.allocator = a
	sb.offs.allocator = a
	sb.lens.allocator = a
}

@(private)
slot_emit_fn :: proc(data: rawptr, bytes: []u8) -> bool {
	sb := (^Slot_Buffer)(data)
	off := len(sb.chunks)
	if _, aerr := append(&sb.chunks, ..bytes); aerr != nil {
		sb.err, sb.read_err = .No_Memory, aerr
		return false
	}
	if _, a1 := append(&sb.offs, off); a1 != nil {
		resize(&sb.chunks, off)
		sb.err, sb.read_err = .No_Memory, a1
		return false
	}
	if _, a2 := append(&sb.lens, len(bytes)); a2 != nil {
		resize(&sb.chunks, off)
		pop(&sb.offs)
		sb.err, sb.read_err = .No_Memory, a2
		return false
	}
	return true
}

@(private)
drain_slot_chunks :: proc(sb: ^Slot_Buffer, emit: Emitter, total: ^Exec_Result) -> bool {
	for idx in 0 ..< len(sb.offs) {
		off, sz := sb.offs[idx], sb.lens[idx]
		if off < 0 || sz < 0 || off + sz > len(sb.chunks) {
			total.err = .No_Memory
			return false
		}
		if !emit_bytes(emit, sb.chunks[off:][:sz]) {
			total.err = .Stopped
			return false
		}
		total.emitted += 1
	}
	return true
}

@(private)
release_slot_worker :: proc(sb: ^Slot_Buffer, idx: int, opts: ^Exec_Options) {
	if sb.wctx == nil {
		return
	}
	wctx := sb.wctx
	sb.wctx = nil
	if opts.workers.fini != nil {
		opts.workers.fini(opts.eval_ctx, idx, wctx)
	}
}

@(private)
release_slot_workers :: proc(slots: []Slot_Buffer, opts: ^Exec_Options) {
	for &sb, k in slots {
		release_slot_worker(&sb, k, opts)
	}
}

@(private)
merge_slot_worker :: proc(sb: ^Slot_Buffer, idx: int, opts: ^Exec_Options) -> Exec_Error {
	if opts.workers.merge == nil || sb.wctx == nil {
		return .None
	}
	wctx := sb.wctx
	sb.wctx = nil
	merr := opts.workers.merge(opts.eval_ctx, idx, wctx)
	if opts.workers.fini != nil {
		opts.workers.fini(opts.eval_ctx, idx, wctx)
	}
	return merr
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
	slots, serr := make([]Slot_Buffer, len(files), alloc)
	if serr != nil {
		return {err = .No_Memory, read_err = serr}
	}
	defer {
		for &s in slots {
			slot_buffer_destroy(&s)
		}
		delete(slots, alloc)
	}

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
		slots:          []Slot_Buffer,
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
		file_stats = file_stats,
	}
	hook.locked_allocator_init(&job.alloc_wrap, alloc)
	job.locked_scratch = locked_scratch_init(&job.alloc_wrap, &job.scratch_wrap, opts.read.scratch)

	run_file :: proc(arg: rawptr, k: int) {
		j := (^File_Job)(arg)
		lalloc := hook.locked_allocator(&j.alloc_wrap)
		sb := &j.slots[k]
		slot_buffer_init_alloc(sb, lalloc)

		wctx := j.opts.workers.init(j.opts.eval_ctx, k, lalloc) if j.opts.workers.init != nil else j.opts.eval_ctx
		defer if j.opts.workers.merge != nil {
			sb.wctx = wctx
		} else if j.opts.workers.fini != nil {
			j.opts.workers.fini(j.opts.eval_ctx, k, wctx)
		}

		f := j.files[k]
		f_route := j.route_opts
		f_route.file_count, f_route.runner, f_route.serial_eval_ctx, f_route.input_bytes = 1, nil, false, len(f.src)
		dec := decide(j.plan, f.spec, f.framing, f_route)

		f_opts := j.opts
		f_opts.runner, f_opts.read.runner, f_opts.workers = nil, nil, {}
		f_opts.eval_ctx, f_opts.file_index, f_opts.file_path, f_opts.allocator = wctx, k, f.path, lalloc
		f_opts.stats = &j.file_stats[k] if len(j.file_stats) > 0 else nil
		if j.locked_scratch.procedure != nil {
			f_opts.read.scratch = j.locked_scratch
		}
		f_opts.emit = Emitter{fn = slot_emit_fn, data = sb}

		f_res := execute(j.plan, &dec, f.src, f_opts)
		if sb.err == .No_Memory {
			f_res.err, f_res.read_err = .No_Memory, sb.read_err
		}
		sb.res = f_res
	}

	tape.fan_each(runner, len(files), run_file, &job)
	defer if opts.workers.merge != nil {
		release_slot_workers(slots, &job.opts)
	}

	total: Exec_Result
	for &sb, k in slots {
		if opts.stats != nil && k < len(file_stats) {
			stats_merge(opts.stats, file_stats[k])
		}
		if sb.err == .No_Memory || sb.res.err == .No_Memory {
			if k + 1 < len(slots) { notify_worker_fallback(&job.opts, k + 1, 0) }
			total.err = .No_Memory
			total.err_file_index = k
			total.read_err = sb.read_err if sb.read_err != nil else sb.res.read_err
			return total
		}
		total.tainted ||= sb.res.tainted
		total.reran_whole ||= sb.res.reran_whole
		if !drain_slot_chunks(&sb, opts.emit, &total) {
			if k + 1 < len(slots) { notify_worker_fallback(&job.opts, k + 1, 0) }
			total.err_file_index = k
			return total
		}
		total.records += sb.res.records
		total.bad_records += sb.res.bad_records
		if sb.res.has_last {
			total.has_last = true
			total.last_falsy = sb.res.last_falsy
		}
		if sb.res.err != .None {
			if k + 1 < len(slots) { notify_worker_fallback(&job.opts, k + 1, 0) }
			total.err, total.err_file_index, total.read_err, total.write_err = sb.res.err, k, sb.res.read_err, sb.res.write_err
			return total
		}
		if merr := merge_slot_worker(&sb, k, &job.opts); merr != .None {
			if k + 1 < len(slots) { notify_worker_fallback(&job.opts, k + 1, 0) }
			total.err = merr
			total.err_file_index = k
			return total
		}
	}
	return total
}
