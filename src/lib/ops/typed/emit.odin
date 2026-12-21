package typed

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Document-to-hook replay for formats whose `unmarshal` walks a materialized `tape.Document` (such as Arrow,
// Parquet, spreadsheets with `Tabular_Ext` virtual keys, and bstury). Uses an explicit stack so deeply nested
// documents never use native recursion.

@(private = "file")
EMIT_INLINE :: 32

@(private = "file")
Emit_Frame :: struct {
	it:     tape.Children,
	lo:     u64,
	is_obj: bool,
}

@(private = "file")
emit_end_lo :: #force_inline proc "contextless" (doc: ^tape.Document, at: tape.Node_Index, lo: u64) -> (u64, bool) {
	if doc.format != nil && doc.format.close_end != nil {
		if ce, ok := doc.format.close_end(doc, at); ok && ce >= lo && ce <= u64(len(doc.src)) {
			return ce, true
		}
	}
	return lo, false
}

// Replays a built `tape.Document` root into `text_hook` iteratively.
@(private)
emit_doc_subtree :: proc(
	doc: ^tape.Document,
	h: ^Text_Reader,
	regs: ^hook.Regs,
	$num_fn: proc "contextless" ([]u8, tape.Node) -> spell.Number,
	a: runtime.Allocator,
	err_out: ^tape.Error,
) {
	r := tape.Reader{doc = doc}
	inline_frames: [EMIT_INLINE]Emit_Frame = ---
	frames := raw_data(inline_frames[:])
	sp, room := 0, EMIT_INLINE
	defer {
		for sp > 0 {
			sp -= 1
			tape.destroy_children(&frames[sp].it)
		}
		hook.free_stack(frames, room, EMIT_INLINE, a)
	}

	cur := tape.ROOT
	act: hook.Action
	for {
		n := doc.nodes[cur]
		if n.kind == .Array || n.kind == .Object {
			regs^, act = text_hook(h, regs^, {lo = n.lo, n = n.n, kind = n.kind, role = .Value}, num_fn)
			if .Dead in h.flags {
				return
			}
			if act == .Skip {
				end_lo, exact := emit_end_lo(doc, cur, n.lo)
				if !exact && h.sp > 1 && frame_owner(&h.frames[h.sp - 1]).kind == .Raw {
					err_out^ = tape.Bad_Option{"raw"}
					return
				}
				regs^, act = text_hook(h, regs^, {lo = end_lo, n = 0, kind = .End, role = .Value}, num_fn)
				if .Dead in h.flags {
					return
				}
			} else {
				it, p, cerr := tape.children(r, cur, a)
				if cerr != nil {
					err_out^ = cerr
					return
				}
				if p != .Found {
					end_lo, _ := emit_end_lo(doc, cur, n.lo)
					regs^, act = text_hook(h, regs^, {lo = end_lo, n = 0, kind = .End, role = .Value}, num_fn)
					if .Dead in h.flags {
						return
					}
				} else {
					if sp == room {
						if gerr := hook.grow_stack(&frames, &room, EMIT_INLINE, a); gerr != nil {
							tape.destroy_children(&it)
							err_out^ = gerr
							return
						}
					}
					frames[sp] = {it = it, lo = n.lo, is_obj = n.kind == .Object}
					sp += 1
				}
			}
		} else {
			regs^, act = text_hook(h, regs^, n, num_fn)
			if .Dead in h.flags {
				return
			}
		}

		// Advance open containers until we yield the next child node or drain the stack.
		advance: for {
			if sp == 0 {
				return
			}
			top := &frames[sp - 1]
			for {
				key, child, cp := tape.next_child(r, &top.it)
				if cp != .Found {
					break
				}
				if top.is_obj {
					key_tok := tape.cell_key(r, top.it) if key == tape.NO_NODE else doc.nodes[key]
					regs^, act = text_hook(h, regs^, {lo = key_tok.lo, n = key_tok.n, kind = key_tok.kind, role = .Key, spelling = key_tok.spelling}, num_fn)
					if .Dead in h.flags {
						return
					}
					if act == .Skip {
						continue
					}
				}
				cur = child
				break advance
			}
			end_lo, _ := emit_end_lo(doc, top.it.container, top.lo)
			tape.destroy_children(&top.it)
			sp -= 1
			regs^, act = text_hook(h, regs^, {lo = end_lo, n = 0, kind = .End, role = .Value}, num_fn)
			if .Dead in h.flags {
				return
			}
		}
	}
}

// Replays a materialized `tape.Document` into a `Text_Reader` hook, returning the walk tuple
// expected by `read`.
@(private, require_results)
unmarshal_doc_walk :: proc(
	doc: ^tape.Document,
	h: ^Text_Reader,
	regs: ^hook.Regs,
	a: runtime.Allocator,
	$num_fn: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number,
) -> (u64, tape.Error, bool) {
	h.base = raw_data(doc.src)
	h.len = u64(len(doc.src))
	emit_err: tape.Error
	emit_doc_subtree(doc, h, regs, num_fn, a, &emit_err)
	if emit_err != nil {
		return 0, emit_err, false
	}
	return u64(len(doc.src)), nil, .Tolerated in doc.flags
}

// Unmarshals `src` into `target` by building a temporary `tape.Document` via `build_fn`
// and replaying it through `unmarshal_doc_walk`. Forces `borrow_strings = false` because the
// temporary document owns its backing buffer and is destroyed on return.
@(require_results)
read_via_build :: proc(
	src: []u8,
	target: rawptr,
	T: typeid,
	spec: $S,
	formats: ^[S]tape.Format,
	$first: tape.Format_Id,
	tag: string,
	uopts: Unmarshal_Options,
	opts: tape.Options,
	allocator: runtime.Allocator,
	$build_fn: proc(src: []u8, spec: S, opts: tape.Options, a: runtime.Allocator) -> (tape.Document, tape.Error),
	$num_fn: proc "contextless" (src: []u8, t: tape.Node) -> spell.Number,
) -> tape.Error {
	#assert(int(min(S)) == 0)
	if spec > max(S) {
		return tape.Bad_Option{"spec"}
	}
	eff_read := uopts
	eff_read.borrow_strings = false
	walk :: proc "contextless" (
		src: []u8,
		opts: tape.Options,
		h: ^Text_Reader,
		regs: ^hook.Regs,
		a: runtime.Allocator,
		ctx: ^runtime.Context,
	) -> (u64, tape.Error, bool) {
		context = ctx^
		s := S(u16(h.format.id - first))
		doc, berr := build_fn(src, s, opts, a)
		if berr != nil {
			return 0, berr, false
		}
		defer tape.destroy(&doc)
		at, uerr, tol := unmarshal_doc_walk(&doc, h, regs, a, num_fn)
		if .Owns_Src in doc.flags && h.path != nil && len(doc.src) > 0 {
			for &step in h.path^ {
				if nm, is_name := step.(tape.Name); is_name && len(nm) > 0 && !outside_text(&h.reader, raw_data(string(nm))) {
					step = tape.Name("")
				}
			}
		}
		return at, uerr, tol
	}
	return read(src, target, T, &formats[spec], tag, opts, eff_read, allocator, Text_Reader, walk)
}
