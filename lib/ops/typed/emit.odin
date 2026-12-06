package typed

import "base:runtime"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// Document-to-hook replay for formats whose `unmarshal` walks a materialized `tape.Document` (such as Arrow,
// Parquet, and spreadsheets with `Tabular_Ext` virtual keys). Uses an explicit stack so deeply nested documents
// never use native recursion.

@(private = "file")
EMIT_INLINE :: 32

@(private = "file")
Emit_Frame :: struct {
	it:     tape.Children,
	is_obj: bool,
}

// Replays a built `tape.Document` subtree into `text_hook` iteratively (zero native recursion).
emit_doc_subtree :: proc(
	doc: ^tape.Document,
	at: tape.Node_Index,
	h: ^Text_Reader,
	regs: ^hook.Regs,
	act: ^hook.Action,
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

	cur := at
	for {
		n := doc.nodes[cur]
		if n.kind == .Array || n.kind == .Object {
			regs^, act^ = text_hook(h, regs^, {lo = n.lo, n = n.n, kind = n.kind, role = .Value}, num_fn)
			if act^ == .Stop {
				return
			}
			if act^ == .Rest {
				// Container was refused or stopped reading; pop up to parent without overwriting `act^`.
			} else if act^ == .Skip {
				regs^, act^ = text_hook(h, regs^, {lo = n.lo, n = 0, kind = .End, role = .Value}, num_fn)
				if act^ == .Stop {
					return
				}
			} else {
				it, p, cerr := tape.children(r, cur, a)
				if cerr != nil {
					err_out^ = cerr
					act^ = .Stop
					return
				}
				if p != .Found {
					regs^, act^ = text_hook(h, regs^, {lo = n.lo, n = 0, kind = .End, role = .Value}, num_fn)
					if act^ == .Stop {
						return
					}
				} else {
					if sp == room {
						if gerr := hook.grow_stack(&frames, &room, EMIT_INLINE, a); gerr != nil {
							tape.destroy_children(&it)
							err_out^ = gerr
							act^ = .Stop
							return
						}
					}
					frames[sp] = {it = it, is_obj = n.kind == .Object}
					sp += 1
				}
			}
		} else {
			regs^, act^ = text_hook(h, regs^, n, num_fn)
			if act^ == .Stop {
				return
			}
		}

		// Advance open containers until we yield the next child node or drain the stack.
		advance: for {
			if sp == 0 {
				return
			}
			top := &frames[sp - 1]
			if act^ != .Rest {
				for {
					key, child, cp := tape.next_child(r, &top.it)
					if cp != .Found {
						break
					}
					if top.is_obj {
						key_tok := tape.cell_key(r, top.it) if key == tape.NO_NODE else doc.nodes[key]
						regs^, act^ = text_hook(h, regs^, {lo = key_tok.lo, n = key_tok.n, kind = .String, role = .Key, spelling = key_tok.spelling}, num_fn)
						if act^ == .Stop {
							return
						}
						if act^ == .Skip {
							continue
						}
						if act^ == .Rest {
							break
						}
					}
					cur = child
					break advance
				}
			}
			tape.destroy_children(&top.it)
			sp -= 1
			regs^, act^ = text_hook(h, regs^, {kind = .End, role = .Value}, num_fn)
			if act^ == .Stop {
				return
			}
		}
	}
}
