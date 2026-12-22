package html

import "base:intrinsics"
import "base:runtime"
import "stury:lib/core/tape"

// Streaming HTML5 validation shared by whole-text `validate_tree_stream` and incremental `validate_pieces`.
// When `check_steps` is false (`budget.steps == 0`), runs the fast `validate_reclaim_cb`; when true, enforces
// `budget.steps` in exact document pre-order while reclaiming finalized subtrees and open-table rows.

@(private)
Validate_State :: struct {
	t:                ^Html_Tree,
	allocator:        runtime.Allocator,
	sf:               Stream_Frames,
	hold_inline:      []u64,
	hold_spill:       [dynamic]u64,
	steps:            u64,
	steps_at:         u64,
	hold_table_lo:    u64,
	hold_steps_at:    u64,
	hold_table_steps: u64,
	hold_exceeded_at: u64,
	repass_table_lo:  u64,
	repass_nth:       u64,
	target_table_lo:  u64,
	target_nth:       u64,
	stride:           u32,
	top:              u32,
	blocked_on:       u32,
	hold_table:       u32,
	hold_parent:      u32,
	tree_spec:        Tree_Spec,
	is_pieces:        bool,
	check_steps:      bool,
	steps_exceeded:   bool,
	has_hold:         bool,
	hold_exceeded:    bool,
	need_repass:      bool,
	in_target_table:  bool,
}

@(private)
validate_state_init :: proc(
	s: ^Validate_State,
	t: ^Html_Tree,
	tree_spec: Tree_Spec,
	opts: Options,
	is_pieces: bool,
	frames_buf: []Stream_Frame,
	hold_buf: []u64,
	allocator: runtime.Allocator,
	target_table_lo := u64(0),
	target_nth := u64(0),
) {
	s^ = {
		t               = t,
		allocator       = allocator,
		hold_inline     = hold_buf,
		stride          = STREAM_BATCH_BUDGET if opts.budget.memory != 0 else STREAM_BATCH_DEFAULT,
		tree_spec       = tree_spec,
		is_pieces       = is_pieces,
		check_steps     = opts.budget.steps != 0 || target_nth != 0,
		target_table_lo = target_table_lo,
		target_nth      = target_nth,
	}
	t.flush_ctx = s
	t.flush_at = s.stride
	if !s.check_steps {
		t.flush_cb = validate_reclaim_cb
		return
	}
	s.top = DOCUMENT if tree_spec == .Document else tree_node(t, DOCUMENT).first
	s.steps = max(u64) if target_nth != 0 else tape.read_steps(opts)
	s.hold_spill.allocator = allocator
	s.sf.frames = frames_buf
	if !stream_frame_push(&s.sf, Stream_Frame{parent = s.top, opening = true}, allocator) {
		t.oom = true
		return
	}
	t.flush_cb = validate_steps_cb
}

@(private)
validate_state_destroy :: proc(s: ^Validate_State) {
	if s.sf.frames_heap {
		runtime.mem_free_with_size(raw_data(s.sf.frames), len(s.sf.frames) * size_of(Stream_Frame), s.allocator)
	}
	delete(s.hold_spill)
	s^ = {}
}

// Finalizes step-budget validation at EOF after `tree_finish`.
@(private)
validate_state_finish :: proc(s: ^Validate_State) {
	if !s.check_steps || s.steps_exceeded || s.t.oom {
		return
	}
	if s.hold_exceeded {
		validate_steps_resolve_hold(s, true)
		return
	}
	validate_steps_flush(s, true)
	if s.hold_exceeded && !s.steps_exceeded {
		validate_steps_resolve_hold(s, true)
	}
}

// Collects all WHATWG HTML parse errors as warnings while keeping option/encoding/UTF-8/budget/OOM errors hard.
@(private)
validate_tree_stream_all :: proc(
	src: []u8,
	tree_spec: Tree_Spec,
	opts: Options,
	fopts: Fragment_Options,
	tree_alloc: runtime.Allocator,
	out_alloc: runtime.Allocator,
) -> (
	warnings: []tape.Fault,
	terr: tape.Error,
) {
	tree: Html_Tree
	from, start, ierr := tree_start_sniff(&tree, src, tree_spec, opts, fopts, 0, .All, tree_alloc, streaming = true)
	if ierr != nil {
		return nil, ierr
	}
	defer tree_destroy(&tree)

	frames_buf: [STREAM_FRAMES_INLINE]Stream_Frame = ---
	hold_buf: [64]u64 = ---
	vs: Validate_State
	validate_state_init(&vs, &tree, tree_spec, opts, false, frames_buf[:], hold_buf[:], tree_alloc, 0, 0)
	defer validate_state_destroy(&vs)
	if tree.oom {
		return nil, runtime.Allocator_Error.Out_Of_Memory
	}

	tok_err := tokenize(src, &tree, on_token, start, from = from, in_foreign = tree.in_foreign, allocator = tree_alloc, ctx = &tree.ctx)
	if vs.steps_exceeded {
		return nil, tape.Exceeded{at = vs.steps_at, kind = .Steps}
	}
	if ferr := tree_finish(&tree, u64(len(src)), tok_err); ferr != nil {
		return nil, ferr
	}
	validate_state_finish(&vs)
	if tree.oom {
		return nil, runtime.Allocator_Error.Out_Of_Memory
	}
	if vs.steps_exceeded {
		return nil, tape.Exceeded{at = vs.steps_at, kind = .Steps}
	}
	if len(tree.errors) == 0 {
		return nil, nil
	}
	out, aerr := make([]tape.Fault, len(tree.errors), out_alloc)
	if aerr != nil {
		return nil, aerr
	}
	for pe, i in tree.errors {
		out[i] = parse_error_fault(pe)
	}
	return out, nil
}

// Streaming HTML5 validation: builds the WHATWG tree while periodically reclaiming closed non-barrier
// subtrees and dead attributes so peak memory stays O(depth) both with and without `budget.steps`.
@(private)
validate_tree_stream :: proc(
	src: []u8,
	tree_spec: Tree_Spec,
	opts: Options,
	fopts: Fragment_Options,
	allocator: runtime.Allocator,
) -> (
	first_err: Parse_Error,
	has_err: bool,
	terr: tape.Error,
) {
	need_repass: bool
	repass_lo, repass_nth: u64
	first_err, has_err, terr, need_repass, repass_lo, repass_nth = validate_tree_stream_pass(src, tree_spec, opts, fopts, allocator, 0, 0)
	if need_repass {
		first_err, has_err, terr, _, _, _ = validate_tree_stream_pass(src, tree_spec, opts, fopts, allocator, repass_lo, repass_nth)
	}
	return first_err, has_err, terr
}

@(private = "file")
validate_tree_stream_pass :: proc(
	src: []u8,
	tree_spec: Tree_Spec,
	opts: Options,
	fopts: Fragment_Options,
	allocator: runtime.Allocator,
	target_table_lo, target_nth: u64,
) -> (
	first_err: Parse_Error,
	has_err: bool,
	terr: tape.Error,
	need_repass: bool,
	repass_table_lo, repass_nth: u64,
) {
	tree: Html_Tree
	from, start, ierr := tree_start_sniff(&tree, src, tree_spec, opts, fopts, 0, .First, allocator, streaming = true)
	if ierr != nil {
		return {}, false, ierr, false, 0, 0
	}
	defer tree_destroy(&tree)

	frames_buf: [STREAM_FRAMES_INLINE]Stream_Frame = ---
	hold_buf: [64]u64 = ---
	vs: Validate_State
	validate_state_init(&vs, &tree, tree_spec, opts, false, frames_buf[:], hold_buf[:], allocator, target_table_lo, target_nth)
	defer validate_state_destroy(&vs)
	if tree.oom {
		return {}, false, runtime.Allocator_Error.Out_Of_Memory, false, 0, 0
	}

	tok_err := tokenize(src, &tree, on_token, start, from = from, in_foreign = tree.in_foreign, allocator = allocator, ctx = &tree.ctx)
	if vs.steps_exceeded {
		if vs.need_repass {
			return {}, false, nil, true, vs.repass_table_lo, vs.repass_nth
		}
		return {}, false, tape.Exceeded{at = vs.steps_at, kind = .Steps}, false, 0, 0
	}
	if ferr := tree_finish(&tree, u64(len(src)), tok_err); ferr != nil {
		return {}, false, ferr, false, 0, 0
	}
	validate_state_finish(&vs)
	if tree.oom {
		return {}, false, runtime.Allocator_Error.Out_Of_Memory, false, 0, 0
	}
	if vs.steps_exceeded {
		if vs.need_repass {
			return {}, false, nil, true, vs.repass_table_lo, vs.repass_nth
		}
		return {}, false, tape.Exceeded{at = vs.steps_at, kind = .Steps}, false, 0, 0
	}
	if len(tree.errors) > 0 {
		return tree.errors[0], true, nil, false, 0, 0
	}
	return {}, false, nil, false, 0, 0
}

@(private = "file", cold)
validate_reclaim_cb :: proc "contextless" (ctx: rawptr) -> bool {
	s := (^Validate_State)(ctx)
	t := s.t
	if !s.is_pieces && s.stride == STREAM_BATCH_DEFAULT && t.at + 256 >= u64(len(t.src)) {
		t.flush_at = max(u32)
		return false
	}
	t.flush_at = t.close_gen + s.stride
	if .Select in t.open_tags {
		return false
	}
	start := min(t.reclaim_from, len(t.stack))
	t.reclaim_from = max(int)
	reclaim_stack_from(t, start)
	if len(t.attrs) >= int(t.attrs_trunc_at) {
		tree_truncate_attrs(t, false)
	}
	return false
}

@(private = "file", cold)
validate_steps_cb :: proc "contextless" (ctx: rawptr) -> bool {
	s := (^Validate_State)(ctx)
	t := s.t
	if !s.is_pieces && s.stride == STREAM_BATCH_DEFAULT && t.at + 256 >= u64(len(t.src)) {
		t.flush_at = max(u32)
		return false
	}
	t.flush_at = t.close_gen + s.stride
	if intrinsics.expect(s.hold_exceeded, false) {
		tbl_node := tree_node(t, s.hold_table)
		if .Open in tbl_node.flags {
			reclaim_open_table_subtree(t, s.hold_table)
			return false
		}
		validate_steps_resolve_hold(s, false)
		return s.steps_exceeded || t.oom
	}
	if s.blocked_on != 0 {
		bn := tree_node(t, s.blocked_on)
		blocked, _ := elem_barrier_state(t, s.blocked_on, bn, !s.has_hold, false, false)
		if blocked {
			if .Select not_in t.open_tags && len(t.attrs) >= int(t.attrs_trunc_at) {
				tree_truncate_attrs(t, false)
			}
			return false
		}
		s.blocked_on = 0
	}
	context = t.ctx
	validate_steps_flush(s, false)
	if intrinsics.expect(s.hold_exceeded, false) {
		tbl_node := tree_node(t, s.hold_table)
		if .Open not_in tbl_node.flags {
			validate_steps_resolve_hold(s, false)
			return s.steps_exceeded || t.oom
		}
		reclaim_open_table_subtree(t, s.hold_table)
		return false
	}
	if .Select not_in t.open_tags && len(t.attrs) >= int(t.attrs_trunc_at) {
		tree_truncate_attrs(t, false)
	}
	return s.steps_exceeded || t.oom
}

@(private = "file")
validate_steps_count_elem :: #force_inline proc(s: ^Validate_State, lo: u64) {
	if intrinsics.expect(s.target_nth != 0, false) {
		if s.in_target_table {
			s.hold_table_steps += 1
			if s.hold_table_steps == s.target_nth {
				s.steps_exceeded = true
				s.steps_at = lo
			}
		}
		return
	}
	if s.has_hold {
		idx := s.hold_table_steps
		s.hold_table_steps += 1
		s.steps -= 1
		if s.steps == 0 {
			s.hold_exceeded = true
			s.hold_exceeded_at = lo
			return
		}
		if idx < u64(len(s.hold_inline)) {
			s.hold_inline[idx] = lo
		} else if s.is_pieces {
			if _, err := append(&s.hold_spill, lo); err != nil {
				s.t.oom = true
			}
		}
		return
	}
	s.steps -= 1
	if s.steps == 0 {
		s.steps_exceeded = true
		s.steps_at = lo
	}
}

@(private = "file")
validate_steps_resolve_hold :: proc "contextless" (s: ^Validate_State, $EOF: bool) {
	t := s.t
	parent_node := tree_node(t, s.hold_parent)
	tbl := s.hold_table
	s.has_hold = false
	if s.target_nth != 0 {
		s.in_target_table = false
		when !EOF {
			if parent_node.first != tbl {
				reclaim_subtrees_range(t, parent_node.first, tbl)
				parent_node.first = tbl
				tree_node(t, tbl).prev = 0
			}
		}
		return
	}
	if parent_node.first == tbl {
		if s.hold_exceeded {
			s.hold_exceeded = false
			s.steps_exceeded = true
			s.steps_at = s.hold_exceeded_at
		}
		return
	}
	at, hit, f_steps := count_steps_range(t, parent_node.first, tbl, s.hold_steps_at)
	when !EOF {
		reclaim_subtrees_range(t, parent_node.first, tbl)
		parent_node.first = tbl
		tree_node(t, tbl).prev = 0
	}
	if hit {
		s.hold_exceeded = false
		s.steps_exceeded = true
		s.steps_at = at
		return
	}
	rem := s.hold_steps_at - f_steps
	if !s.hold_exceeded && rem > s.hold_table_steps {
		s.steps = rem - s.hold_table_steps
		return
	}
	s.hold_exceeded = false
	s.steps_exceeded = true
	if f_steps == 0 {
		s.steps_at = s.hold_exceeded_at
	} else if rem <= u64(len(s.hold_inline)) {
		s.steps_at = s.hold_inline[rem - 1]
	} else if s.is_pieces {
		s.steps_at = s.hold_spill[rem - 1 - u64(len(s.hold_inline))]
	} else {
		s.need_repass = true
		s.repass_table_lo = s.hold_table_lo
		s.repass_nth = rem
	}
}

@(private = "file")
validate_steps_flush :: proc(s: ^Validate_State, $EOF: bool) {
	t := s.t
	top := s.top
	s.blocked_on = 0

	outer: for !s.steps_exceeded && !s.hold_exceeded && !t.oom && s.sf.frame_len > 0 {
		f := &s.sf.frames[s.sf.frame_len - 1]
		parent := f.parent
		parent_node := tree_node(t, parent)

		from, need_scan, pause := stream_frame_begin(t, f, parent, parent_node, top, EOF)
		if pause {
			break outer
		}

		if need_scan {
			for !s.steps_exceeded && !s.hold_exceeded && !t.oom {
				end, end_node := stream_find_elem(t, from)

				if end == 0 {
					when !EOF {
						if still_open(t, parent, top, parent_node) {
							// Reclaim leading non-element nodes (comments/PIs/doctypes/non-last text) to bound RAM.
							if from != 0 {
								stop := parent_node.last if (parent_node.last != 0 && tree_node(t, parent_node.last).kind == .Text) else 0
								stream_reclaim_before(t, parent_node, from, stop, tree_node(t, stop) if stop != 0 else nil)
							}
							break outer
						}
					}
					if f.opening && parent == top {
						f.opening = false
						if s.target_nth == 0 {
							s.steps -= 1
							if s.steps == 0 {
								s.steps_exceeded = true
								s.steps_at = 0
								return
							}
						}
					}
					when !EOF { stream_reclaim_before(t, parent_node, from, 0, nil) }
					break
				}

				when !EOF {
					blocked, foster_hold := elem_barrier(t, end, end_node, !s.has_hold, false, false)
					if intrinsics.expect(blocked, false) {
						s.blocked_on = end
						break outer
					}
					if intrinsics.expect(foster_hold, false) {
						if f.opening && parent == top {
							f.opening = false
							if s.target_nth == 0 {
								root_lo := end_node.lo if s.tree_spec == .Document else 0
								s.steps -= 1
								if s.steps == 0 {
									s.steps_exceeded = true
									s.steps_at = root_lo
									return
								}
							}
						}
						stream_reclaim_before(t, parent_node, from, end, end_node)
						s.has_hold = true
						s.hold_table = end
						s.hold_parent = parent
						s.hold_table_lo = end_node.lo
						s.hold_steps_at = s.steps
						s.hold_table_steps = 0
						s.hold_exceeded = false
						clear(&s.hold_spill)
						if s.target_nth != 0 && end_node.lo == s.target_table_lo {
							s.in_target_table = true
						}
						validate_steps_count_elem(s, end_node.lo)
						if s.steps_exceeded || s.hold_exceeded || t.oom {
							return
						}
						if !stream_frame_push(&s.sf, Stream_Frame{parent = end, foster_hold = true}, s.allocator) {
							t.oom = true
							return
						}
						continue outer
					}
				}

				if f.opening && parent == top {
					f.opening = false
					if s.target_nth == 0 {
						root_lo := end_node.lo if s.tree_spec == .Document else 0
						s.steps -= 1
						if s.steps == 0 {
							s.steps_exceeded = true
							s.steps_at = root_lo
							return
						}
					}
				}
				when !EOF { stream_reclaim_before(t, parent_node, from, end, end_node) }

				if .Has_Elem in end_node.flags {
					was_target := s.target_nth != 0 && !s.in_target_table && end_node.lo == s.target_table_lo && is_html(end_node, .Table)
					if was_target {
						s.in_target_table = true
						s.hold_table_steps = 0
					}
					validate_steps_count_elem(s, end_node.lo)
					if s.steps_exceeded || s.hold_exceeded || t.oom {
						return
					}
					if !stream_frame_push(&s.sf, Stream_Frame{parent = end, foster_hold = was_target}, s.allocator) {
						t.oom = true
						return
					}
					continue outer
				}

				// Leaf element (no element children; closed by `elem_barrier`).
				when !EOF {
					reclaim_children_or_text(t, end, end_node)
				}
				nxt, has_next, lp := stream_leaf_advance(t, f, parent, parent_node, end, end_node, top, EOF)
				if has_next {
					from = nxt
					continue
				}
				if lp {
					break outer
				}
				break
			}
		}

		if s.steps_exceeded || s.hold_exceeded || t.oom {
			return
		}
		prev_child := f.prev_child
		was_foster := f.foster_hold
		when !EOF {
			if prev_child != 0 {
				parent_node.first = 0
				parent_node.last = 0
				reclaim_node(t, prev_child)
			}
		} else {
			_ = prev_child
		}
		s.sf.frame_len -= 1
		if was_foster {
			if s.has_hold {
				validate_steps_resolve_hold(s, EOF)
				if s.steps_exceeded || t.oom {
					return
				}
			} else if s.in_target_table {
				s.in_target_table = false
			}
		}
		if s.sf.frame_len > 0 {
			s.sf.frames[s.sf.frame_len - 1].prev_child = parent
		}
	}
}
