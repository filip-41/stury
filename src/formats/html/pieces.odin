package html

import "base:runtime"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Incremental streaming reads for HTML5 texts arriving in windows (`Options.pieces != nil`).
// Incoming windows feed chunks into the tokenizer and tree builder at safe UTF-8,
// entity, and markup boundaries. `validate` reclaims finalized subtrees via `Validate_State`, detaches
// open-stack metadata, and advances `p.keep` past consumed raw bytes so both raw window retention and
// tree memory stay O(depth).

@(private = "file")
Piece :: struct {
	using state:     hook.Piece_State,
	tree:            Html_Tree,
	stream:          Stream_Pause,
	val:             Validate_State,
	tree_spec:       Tree_Spec,
	error_mode:      Error_Mode,
	tree_open:       bool,
	tree_done:       bool,
	release_src:     bool,
	deferred_depth:  bool,
	deferred_err_at: u64,
	seen_to:         u64,
}

@(private = "file")
piece_free :: proc(p: ^tape.Pieces) {
	s := (^Piece)(p.state)
	validate_state_destroy(&s.val)
	if s.tree_open {
		tree_destroy(&s.tree)
		s.tree_open = false
	}
	hook.piece_release(p)
}

@(private = "file")
piece_budget_err :: #force_inline proc "contextless" (s: ^Piece, err: tape.Error) -> tape.Error {
	return hook.memory_budget_error(&s.lists, hook.memory_budget_error(&s.blocks, err))
}

@(private = "file")
piece_fail :: proc(p: ^tape.Pieces, s: ^Piece, err: tape.Error) -> (bool, tape.Error) {
	validate_state_destroy(&s.val)
	if s.tree_open {
		tree_destroy(&s.tree)
		s.tree_open = false
	}
	p.more, p.open = false, nil
	return false, piece_budget_err(s, err)
}

@(private = "file")
piece_feed_tree :: proc(
	p: ^tape.Pieces,
	s: ^Piece,
	text: []u8,
	to: u64,
	tree_spec: Tree_Spec,
	opts: Options,
	fopts: Fragment_Options,
	error_mode: Error_Mode,
	release_src: bool,
	caller: runtime.Allocator,
) -> (
	ready: bool,
	err: tape.Error,
) {
	_ = hook.piece_blocks(p, opts.budget.memory, caller)
	lists := hook.piece_lists(p)

	if !s.tree_open && !s.tree_done {
		from := u64(0)
		enc := Encoding.Utf_8
		enc_at := u64(0)
		found := false
		if tree_spec == .Document {
			if !p.last && to < PRESCAN_BYTES {
				p.more, p.at, p.keep, p.open = true, to, 0, nil
				return false, nil
			}
			enc, enc_at, from, found = sniffed(text[:min(to, PRESCAN_BYTES)])
			if found && (enc == .Replacement || enc == .Utf_16be || enc == .Utf_16le) {
				return piece_fail(p, s, tape.Fault{at = enc_at, rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Encoding)})
			}
		}
		start, ierr := tree_init(&s.tree, text, tree_spec, opts, fopts, error_mode, lists, streaming = release_src)
		if ierr != nil {
			return piece_fail(p, s, ierr)
		}
		s.tree_open = true
		s.tree_spec = tree_spec
		s.error_mode = error_mode
		s.release_src = release_src
		if release_src {
			validate_state_init(&s.val, &s.tree, tree_spec, opts, true, nil, nil, lists)
			if s.tree.oom {
				return piece_fail(p, s, runtime.Allocator_Error.Out_Of_Memory)
			}
		}
		if tree_spec == .Document {
			s.tree.encoding = enc if found else .Utf_8
			s.tree.tentative = !found
			s.tree.enc_at = enc_at
		}
		s.stream = {
			pos        = from,
			judged     = from,
			content    = start,
			in_foreign = s.tree.in_foreign,
		}
		s.seen_to = from
	}

	s.tree.src = text
	s.tree.src_from = p.from
	s.tree.in_pieces = !p.last

	scan_from := max(s.seen_to, p.from)
	if s.deferred_depth {
		if scan_from < to {
			scan_encoding_bytes(text[scan_from:to], &s.tree.seen_high, &s.tree.seen_esc, &s.tree.seen_bad_utf8, &s.tree.utf8_tail, &s.tree.utf8_tail_n)
			s.seen_to = to
		}
		if p.last && s.tree.utf8_tail_n > 0 {
			s.tree.seen_bad_utf8 = true
		}
		if !encoding_ok_seen(s.tree.encoding, s.tree.seen_high, s.tree.seen_esc, s.tree.seen_bad_utf8) {
			return piece_fail(p, s, tape.Fault{at = s.tree.enc_at, rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Encoding)})
		}
		if !p.last {
			p.more, p.at, p.keep, p.open = true, to, to if s.release_src else 0, nil
			return false, nil
		}
		return piece_fail(p, s, tape.Exceeded{at = s.deferred_err_at, kind = .Depth})
	}

	if !s.tree.tentative && s.tree.encoding != .Utf_8 {
		if s.tree.encoding == .Windows_1252 {
			if scan_from < to {
				scan_encoding_bytes(text[scan_from:to], &s.tree.seen_high, &s.tree.seen_esc, &s.tree.seen_bad_utf8, &s.tree.utf8_tail, &s.tree.utf8_tail_n)
				s.seen_to = to
				scan_from = to
			}
			if p.last && s.tree.utf8_tail_n > 0 {
				s.tree.seen_bad_utf8 = true
			}
			if s.tree.seen_bad_utf8 {
				return piece_fail(p, s, tape.Fault{at = s.tree.enc_at, rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Encoding)})
			}
		} else if scan_from < to && !reads_as_utf8(text[scan_from:to], s.tree.encoding) {
			return piece_fail(p, s, tape.Fault{at = s.tree.enc_at, rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Encoding)})
		}
	}

	s.tree.seen_to = scan_from
	tok_err := tokenize_chunk(text, &s.tree, &s.stream, to, p.last, lists)
	if s.tree.misread {
		return piece_fail(p, s, tape.Fault{at = s.tree.at, rules = &RULES, kind = .Bad_Char, detail = u8(Detail.Encoding)})
	}
	if s.tree.too_many {
		return piece_fail(p, s, tape.Exceeded{at = s.tree.at, kind = .Nodes})
	}
	if s.tree.oom {
		return piece_fail(p, s, runtime.Allocator_Error.Out_Of_Memory)
	}
	if s.val.steps_exceeded {
		return piece_fail(p, s, tape.Exceeded{at = s.val.steps_at, kind = .Steps})
	}
	if tok_err != nil {
		return piece_fail(p, s, tok_err)
	}
	if s.tree.too_deep {
		if !p.last && !s.tree.tentative && s.tree.encoding != .Utf_8 {
			s.deferred_depth = true
			s.deferred_err_at = s.tree.at
			if scan_from < to {
				scan_encoding_bytes(text[scan_from:to], &s.tree.seen_high, &s.tree.seen_esc, &s.tree.seen_bad_utf8, &s.tree.utf8_tail, &s.tree.utf8_tail_n)
				s.seen_to = to
			}
			p.more, p.at, p.keep, p.open = true, to, to if s.release_src else 0, nil
			return false, nil
		}
		return piece_fail(p, s, tape.Exceeded{at = s.tree.at, kind = .Depth})
	}

	if !p.last {
		if s.release_src {
			keep := s.stream.pos
			if len(s.tree.pending) > 0 {
				keep = min(keep, s.tree.pending[0].lo)
			}
			tree_detach_window(&s.tree)
			if s.tree.oom {
				return piece_fail(p, s, runtime.Allocator_Error.Out_Of_Memory)
			}
			if scan_from < keep {
				scan_encoding_bytes(text[scan_from:keep], &s.tree.seen_high, &s.tree.seen_esc, &s.tree.seen_bad_utf8, &s.tree.utf8_tail, &s.tree.utf8_tail_n)
				s.seen_to = max(s.seen_to, keep)
			}
			p.more, p.at, p.keep, p.open = true, to, keep, nil
		} else {
			if scan_from < s.stream.pos {
				scan_encoding_bytes(text[scan_from:s.stream.pos], &s.tree.seen_high, &s.tree.seen_esc, &s.tree.seen_bad_utf8, &s.tree.utf8_tail, &s.tree.utf8_tail_n)
				s.seen_to = max(s.seen_to, s.stream.pos)
			}
			p.more, p.at, p.keep, p.open = true, to, 0, nil
		}
		return false, nil
	}

	ferr := tree_finish(&s.tree, to, tok_err)
	if ferr != nil {
		return piece_fail(p, s, ferr)
	}
	if s.release_src {
		validate_state_finish(&s.val)
		if s.tree.oom {
			return piece_fail(p, s, runtime.Allocator_Error.Out_Of_Memory)
		}
		if s.val.steps_exceeded {
			return piece_fail(p, s, tape.Exceeded{at = s.val.steps_at, kind = .Steps})
		}
	}
	s.tree_done = true
	p.more, p.open = false, nil
	return true, nil
}

@(private)
piece_read :: proc(
	src: []u8, $S: Spec, opts: Options, fopts: Fragment_Options, h: ^$H, regs: ^hook.Regs, allocator: runtime.Allocator, ctx: ^runtime.Context,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), keep_state: ^Kept = nil,
) -> (u64, tape.Error, bool) {
	hook.check(H)
	p := opts.pieces
	s, text, to, e := hook.piece_begin(p, Piece, piece_free, src)
	if e != nil { return 0, e, false }
	tree_spec := Tree_Spec.Fragment if S == .Fragment else .Document
	ready, ferr := piece_feed_tree(p, s, text, to, tree_spec, opts, fopts, .None, false, allocator)
	if ferr != nil { return 0, ferr, false }
	if !ready { return 0, nil, false }
	defer {
		if s.tree_open {
			tree_destroy(&s.tree)
			s.tree_open = false
		}
	}
	context = ctx^
	s.tree.src = text
	r := stream_emit_eof(&s.tree, tree_spec, opts, h, regs, tape.read_steps(opts), keep_state, true, on)
	at, walk_err, _ := hook.walk_error(r, &RULES)
	return at, piece_budget_err(s, walk_err), false
}

@(private)
validate_pieces :: proc(src: []u8, $S: Spec, opts: Options, fopts: Fragment_Options, allocator: runtime.Allocator) -> tape.Error {
	if e := tape.options_refused(&FORMATS[S], opts); e != nil { return e }
	if !tape.validate_dups(&FORMATS[S], opts) { return tape.Bad_Option{"dups"} }
	p := opts.pieces
	if p == nil { return tape.Bad_Option{"pieces"} }
	s, text, to, e := hook.piece_begin(p, Piece, piece_free, src)
	if e != nil { return e }
	tree_spec := Tree_Spec.Fragment if S == .Fragment else .Document
	ready, ferr := piece_feed_tree(p, s, text, to, tree_spec, opts, fopts, .First, true, allocator)
	if ferr != nil { return ferr }
	if !ready { return nil }
	defer {
		validate_state_destroy(&s.val)
		if s.tree_open {
			tree_destroy(&s.tree)
			s.tree_open = false
		}
	}
	return parse_error_fault(s.tree.errors[0]) if len(s.tree.errors) > 0 else nil
}

@(private)
build_pieces :: proc(src: []u8, $S: Spec, opts: Options, fopts: Fragment_Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	bctx := Build_Ctx{spec = S, fopts = fopts}
	defer kept_destroy(&bctx.kept)
	context.user_ptr = &bctx
	walk :: proc(src: []u8, opts: Options, h: ^build.Builder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		bctx := (^Build_Ctx)(ctx.user_ptr)
		if opts.pieces.last {
			scratch := hook.piece_lists(opts.pieces)
			bctx.scratch = scratch
			xo, _ := opts.format.(tape.Xml_Options)
			bctx.kept = Kept{infer = xo.infer}
			bctx.kept.ends.allocator, bctx.kept.texts.allocator, bctx.kept.pieces.allocator, bctx.kept.open.allocator = scratch, scratch, scratch, scratch
		}
		return piece_read(src, S, opts, bctx.fopts, h, regs, a, ctx, build.builder_hook_facts, &bctx.kept if opts.pieces.last else nil)
	}
	return build.read_build_pieces(src, &FORMATS[S], &RULES, opts, caller, Piece, walk, build_finish)
}

@(private)
find_pieces :: proc(src: []u8, path: []tape.Step, $S: Spec, read: tape.Read_Options, opts: Options, fopts: Fragment_Options, caller: runtime.Allocator) -> (tape.Span_Answer, tape.Error) {
	fopts_local := fopts
	context.user_ptr = &fopts_local
	walk :: proc(src: []u8, opts: Options, h: ^build.Finder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		fo := (^Fragment_Options)(ctx.user_ptr)^
		return piece_read(src, S, opts, fo, h, regs, a, ctx, build.finder_key_skip_hook)
	}
	return build.read_find_pieces(src, path, &FORMATS[S], read, opts, caller, respell, Piece, walk)
}

@(private)
scan_pieces :: proc(src: []u8, demand: ^tape.Demand, $S: Spec, read: tape.Read_Options, opts: Options, fopts: Fragment_Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	sctx := Build_Ctx{spec = S, fopts = fopts}
	defer kept_destroy(&sctx.kept)
	context.user_ptr = &sctx
	walk :: proc(src: []u8, opts: Options, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		sctx := (^Build_Ctx)(ctx.user_ptr)
		if opts.pieces.last {
			scratch := hook.piece_lists(opts.pieces)
			sctx.scratch = scratch
			xo, _ := opts.format.(tape.Xml_Options)
			sctx.kept = Kept{infer = xo.infer}
			sctx.kept.ends.allocator, sctx.kept.texts.allocator, sctx.kept.pieces.allocator, sctx.kept.open.allocator = scratch, scratch, scratch, scratch
		}
		at, err, tol := piece_read(src, S, opts, sctx.fopts, h, regs, a, ctx, build.scanner_hook, &sctx.kept if opts.pieces.last else nil)
		h.scattered = !opts.pieces.more && err == nil
		return at, err, tol
	}
	doc, err := build.read_scan_pieces(src, demand, &FORMATS[S], read, opts, caller, Piece, walk)
	if err == nil && !opts.pieces.more {
		if !seal_state(&doc, &sctx.kept, doc.allocator) {
			tape.destroy(&doc)
			s := (^Piece)(opts.pieces.state)
			return {}, piece_budget_err(s, runtime.Allocator_Error.Out_Of_Memory) if s != nil else runtime.Allocator_Error.Out_Of_Memory
		}
	}
	return doc, err
}
