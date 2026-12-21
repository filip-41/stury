// Public partial-model types, one-shot/document partial loading, and open-spine resolution.
package model

import "base:runtime"
import "core:mem"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/schema/rules"

Partial_Status :: enum u8 { Complete, Partial, Error }

Partial_Result :: struct {
	status:   Partial_Status,
	at, keep: u64,         // bytes consumed (`Pieces.at`) and lowest byte caller must retain (`Pieces.keep`)
	open:     []tape.Step, // borrowed path to currently incomplete value/key (empty when root closed)
	// Root struct fields fully closed & validated so far (check with `model.was_set`).
	// Ownership: caller-owned on one-shot `load_partial` / `load_partial_document` (free via `model.destroy(&res.complete, allocator)`
	// if the root struct has >128 fields; nil/no-op for <=128 fields), borrowed from `Partial_Stream` on `partial_feed`
	// (valid until the next `partial_feed` or `partial_destroy`).
	complete: Fields_Set,
	err:      Error, // nil unless status == .Error
}

// Piece-walk hook wrappers omitting `.Expects` so `piece_track` observes every key token for `Pieces.open`
// and window-resume offsets without altering the non-piece `Stream_Loader` / `Refusing_Loader` hot paths.
Partial_Stream_Hook :: struct {
	loader:   ^Stream_Loader,
	protocol: hook.Protocol({.Skips}, hook.Unused, hook.Unused, hook.Unused),
}

Partial_Refusing_Hook :: struct {
	loader:   ^Refusing_Loader,
	protocol: hook.Protocol({}, hook.Unused, hook.Unused, hook.Unused),
}

// Resumable incremental partial-model decoder for streaming formats. Initialize with `partial_init`, feed chunks
// via `partial_feed_one`, and release with `partial_destroy` / `model.destroy`.
Partial_Stream :: struct($T: typeid) {
	core: Partial_Stream_Core,
}

// Type-erased core of `Partial_Stream($T)` so format streaming adapters instantiate once per format mode.
Partial_Stream_Core :: struct {
	mv:           Model_View,
	out:          rawptr,
	sink:         ^Sink,
	opts:         Load_Opts,
	caller_alloc: runtime.Allocator,
	pieces:       tape.Pieces,
	state:        ^Partial_State,
}

// Decodes a complete or `.Cut` `tape.Document` into `out` under compiled model `m`.
// Open containers along `open` defer close-only checks (`.Required`, defaults, lower bounds, struct validators,
// `judging`) while closed containers and scalars validate eagerly.
// `Partial_Result.open` borrows `open`; `Partial_Result.complete` is caller-owned (free with `model.destroy(&res.complete, allocator)`
// if the root struct has >128 fields).
@(require_results)
load_partial_document :: #force_inline proc(
	m: ^Model($T), doc: ^tape.Document, open: []tape.Step, out: ^T,
	sink: ^Sink = nil, opts := Load_Opts{}, allocator := context.allocator,
) -> Partial_Result {
	if m == nil || out == nil {
		return {status = .Error, err = Model_Error{kind = .Bad_Option, want = {text = "document"}}}
	}
	return load_partial_document_raw(model_view(m), doc, open, rawptr(out), sink, opts, allocator)
}

@(private, require_results)
load_partial_document_raw :: proc(
	mv: Model_View, doc: ^tape.Document, open: []tape.Step, out: rawptr,
	sink: ^Sink, opts: Load_Opts, allocator: runtime.Allocator,
) -> Partial_Result {
	if mv.plan == nil || doc == nil || out == nil || mv.ti == nil || len(mv.plan.nodes) == 0 {
		return {status = .Error, err = Model_Error{kind = .Bad_Option, want = {text = "document"}}}
	}
	if doc.partial != nil {
		return {status = .Error, err = Model_Error{kind = .Unsupported, want = {text = "partial"}}}
	}
	is_cut := .Cut in doc.flags
	if len(doc.nodes) == 0 {
		if !is_cut {
			return {status = .Error, err = Model_Error{kind = .Bad_Option, want = {text = "document"}}}
		}
		mem.zero(out, mv.ti.size)
		return {status = .Partial, at = doc.root_close, open = open}
	}
	policy, ok := resolve_dups(opts.dups, doc.format)
	if !ok { return {status = .Error, err = Model_Error{kind = .Bad_Option, want = {text = "dups"}}} }
	sc: Scratch_Scope; scratch_begin(&sc, opts, allocator); defer scratch_end(&sc)
	room: [SCRATCH_ROOM]u8 = ---; scratch_room(&sc, room[:])
	return finish_partial_doc(mv, doc, open, -1, doc.root_close, is_cut, false, out, sink, opts, policy, &sc, allocator, doc.root_close, 0)
}

@(private = "file")
finish_partial_doc :: proc(
	mv: Model_View, doc: ^tape.Document, open: []tape.Step, open_depth: int, dangling_at: u64,
	is_cut, keys_once: bool, out: rawptr, sink: ^Sink, opts: Load_Opts, policy: tape.Duplicates,
	sc: ^Scratch_Scope, caller_out: runtime.Allocator, at, keep: u64,
) -> Partial_Result {
	complete: Fields_Set
	err := run_partial_doc_raw(
		mv.plan, mv.judging, doc, open, open_depth, dangling_at, is_cut && open_depth != 0,
		keys_once, out, mv.ti, sink, opts, policy, sc, caller_out, &complete, caller_out,
	)
	if err != nil {
		fields_set_destroy(&complete, caller_out)
		return {status = .Error, at = at, keep = keep, err = err}
	}
	return {status = .Partial if is_cut else .Complete, at = at, keep = keep, open = open if (is_cut && open_depth < 0) else nil, complete = complete}
}

// One-shot partial decode of prefix `src` using any format's `tape.Reads`.
// Builds with `Pieces{so_far = true, last = false}`, and if the root value closed runs a tail pass with `last = true`
// so trailing garbage is caught. `Partial_Result.open` is nil (the temporary `Pieces` does not outlive the call; use
// `Partial_Stream` or `load_partial_document` to inspect the borrowed `open` path). `Partial_Result.complete` is
// caller-owned (free with `model.destroy(&res.complete, allocator)` if the root struct has >128 fields).
@(require_results)
load_partial :: #force_inline proc(
	m: ^Model($T), src: []u8, format: ^tape.Format, reads: ^tape.Reads, out: ^T,
	sink: ^Sink = nil, opts := Load_Opts{}, allocator := context.allocator,
) -> Partial_Result {
	if format == nil || reads == nil || reads.build == nil || out == nil {
		return {status = .Error, err = Model_Error{kind = .Bad_Option, want = {text = "format"}}}
	}
	if m == nil {
		return {status = .Error, err = Model_Error{kind = .Bad_Option, want = {text = "target"}}}
	}
	return load_partial_raw(model_view(m), src, format, reads, rawptr(out), sink, opts, allocator)
}

@(private, require_results)
load_partial_raw :: proc(
	mv: Model_View, src: []u8, format: ^tape.Format, reads: ^tape.Reads, out: rawptr,
	sink: ^Sink, opts: Load_Opts, allocator: runtime.Allocator,
) -> Partial_Result {
	if mv.plan == nil || mv.ti == nil || len(mv.plan.nodes) == 0 {
		return {status = .Error, err = Model_Error{kind = .Bad_Option, want = {text = "target"}}}
	}
	policy, ok := resolve_dups(opts.dups, format)
	if !ok {
		return {status = .Error, err = Model_Error{kind = .Bad_Option, want = {text = "dups"}}}
	}

	sc: Scratch_Scope
	scratch_begin(&sc, opts, allocator)
	defer scratch_end(&sc)
	room: [SCRATCH_ROOM]u8 = ---
	scratch_room(&sc, room[:])

	p := tape.Pieces{so_far = true, last = false, allocator = sc.scratch}
	defer tape.destroy(&p)

	partial_build_err :: proc(berr: tape.Error, p: ^tape.Pieces, opts: Load_Opts, sp: ^Scratch_Scope, sink: ^Sink) -> Partial_Result {
		if _, is_oom := berr.(runtime.Allocator_Error); is_oom && opts.budget.memory > 0 {
			return {status = .Error, at = p.at, keep = p.keep, err = scratch_oom_error(sp)}
		}
		return {status = .Error, at = p.at, keep = p.keep, err = map_build_fault(berr, sink)}
	}
	b_opts := tape.Options{budget = opts.budget, dups = policy, format = opts.format, pieces = &p, scratch = sc.scratch}
	doc, berr := reads.build(format, src, b_opts, sc.scratch)
	if berr != nil { return partial_build_err(berr, &p, opts, &sc, sink) }
	if p.more {
		open_depth := len((^hook.Piece_State)(p.state).opened) if p.state != nil else 0
		if open_depth == 0 && len(doc.nodes) > 0 {
			tape.destroy(&doc)
			p.last = true
			doc, berr = reads.build(format, src, b_opts, sc.scratch)
			if berr != nil { return partial_build_err(berr, &p, opts, &sc, sink) }
		}
	}
	defer tape.destroy(&doc)

	if len(doc.nodes) == 0 {
		if p.more || .Cut in doc.flags {
			mem.zero(out, mv.ti.size)
			return {status = .Partial, at = p.at, keep = p.keep}
		}
		return {status = .Error, at = p.at, keep = p.keep, err = Model_Error{kind = .Bad_Option, want = {text = "document"}}}
	}
	if doc.partial != nil {
		return {status = .Error, at = p.at, keep = p.keep, err = Model_Error{kind = .Unsupported, want = {text = "partial"}}}
	}

	is_cut := p.more || .Cut in doc.flags
	open_depth, dangling_at := 0, p.at
	if is_cut { open_depth, dangling_at = piece_open_dangling(&p, format, src) }
	return finish_partial_doc(mv, &doc, p.open, open_depth if is_cut else 0, dangling_at, is_cut, !is_cut && policy == .Refuse, out, sink, opts, policy, &sc, allocator, p.at, p.keep)
}

@(private)
piece_open_dangling :: proc(p: ^tape.Pieces, format: ^tape.Format, text: []u8) -> (open_depth: int, dangling_at: u64) {
	dangling_at = p.at
	if p.state == nil { return 0, dangling_at }
	pstate := (^hook.Piece_State)(p.state)
	open_depth = len(pstate.opened)
	if open_depth > 0 {
		lv := pstate.opened[open_depth - 1]
		if lv.object && lv.key.kind != .End {
			dangling_at = lv.key.lo
			if format != nil && format.bounds != nil {
				head, _ := format.bounds(text, lv.key)
				dangling_at -= min(dangling_at, u64(head))
			}
		}
	}
	return open_depth, dangling_at
}

@(private)
run_partial_doc_raw :: proc(
	plan: ^Type_Plan, judging: ^Applied, doc: ^tape.Document, open: []tape.Step,
	open_depth: int, dangling_at: u64, root_open, keys_once: bool,
	out: rawptr, ti: ^runtime.Type_Info, sink: ^Sink, opts: Load_Opts, policy: tape.Duplicates,
	sc: ^Scratch_Scope, caller_out: runtime.Allocator,
	complete_out: ^Fields_Set, complete_alloc: runtime.Allocator,
) -> Error {
	pctx := Partial_Doc_Ctx{root_complete = complete_out, root_complete_alloc = complete_alloc}
	if root_open && len(doc.nodes) > 0 && doc.nodes[0].kind >= .Array {
		open_nodes, dangling_key, has_dangling, ok := resolve_open_spine(doc, open, open_depth, sc.scratch)
		if !ok { return scratch_oom_error(sc) }
		pctx.open_nodes, pctx.dangling_key, pctx.dangling_key_at, pctx.has_dangling_key = open_nodes, dangling_key, dangling_at, has_dangling
	}
	return load_value_scoped_raw(plan, judging, rules.Node_Ref{doc, tape.ROOT}, out, ti, sink, opts, policy, sc, caller_out, keys_once = keys_once, pctx = &pctx)
}

@(private)
resolve_open_spine :: proc(
	doc: ^tape.Document, open: []tape.Step, open_depth: int, scratch: runtime.Allocator,
) -> (nodes: []tape.Node_Index, dangling_key: string, has_dangling, ok: bool) {
	max_containers := open_depth if open_depth > 0 else len(open) + 1
	dyn, derr := make([dynamic]tape.Node_Index, 0, min(max_containers, 32), scratch)
	if derr != nil || append(&dyn, tape.ROOT) == 0 { return nil, "", false, false }
	cur, step_i := tape.ROOT, 0
	r := tape.Reader{doc = doc}
	kbuf: [128]u8 = ---
	doc_len := u64(len(doc.nodes))

	for len(dyn) < max_containers && step_i < len(open) {
		cn := doc.nodes[cur]
		next_node := tape.NO_NODE
		if cn.kind == .Object {
			nm, is_nm := open[step_i].(tape.Name)
			if !is_nm { break }
			ch, p, cerr := tape.children(r, cur, scratch, .Group)
			if cerr != nil { return nil, "", false, false }
			defer tape.destroy_children(&ch)
			if p != .Found { break }
			for {
				kn, vn, np := tape.next_child(r, &ch, .Group)
				if np != .Found { break }
				if u64(vn) + u64(doc.nodes[vn].n) != doc_len || doc.nodes[vn].kind < .Array { continue }
				if open_depth <= 0 && doc.format != nil && doc.format.close_end != nil {
					if ce, cok := doc.format.close_end(doc, vn); cok && ce < doc.root_close { continue }
				}
				ktok := doc.nodes[kn] if kn != tape.NO_NODE else tape.cell_key(r, ch)
				ks, kown, kst := tape.decode_text(doc, ktok, kbuf[:], scratch)
				if kst == .Out_Of_Memory { return nil, "", false, false }
				matched := kst == .Ok && ks == string(nm)
				if kown != nil { delete(kown, scratch) }
				if matched { next_node = vn }
			}
		} else if cn.kind == .Array {
			want_idx, is_idx := open[step_i].(tape.Index)
			if !is_idx { break }
			vn, ep := tape.element(r, cur, int(want_idx))
			if ep == .Found && u64(vn) + u64(doc.nodes[vn].n) == doc_len && doc.nodes[vn].kind >= .Array {
				closed := false
				if open_depth <= 0 && doc.format != nil && doc.format.close_end != nil {
					if ce, cok := doc.format.close_end(doc, vn); cok && ce < doc.root_close { closed = true }
				}
				if !closed { next_node = vn }
			}
		} else {
			break
		}
		if next_node == tape.NO_NODE { break }
		if _, aerr := append(&dyn, next_node); aerr != nil { return nil, "", false, false }
		cur = next_node
		step_i += 1
	}

	if doc.nodes[cur].kind == .Object && step_i < len(open) {
		if nm, is_nm := open[step_i].(tape.Name); is_nm {
			dangling_key = string(nm)
			has_dangling = true
		}
	}
	return dyn[:], dangling_key, has_dangling, true
}
