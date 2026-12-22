package yaml

import "base:runtime"
import "stury:lib/base/kernel"
import "stury:lib/core/hook"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Reads YAML texts arriving in piece windows (`Options.pieces`).
//
// In multi-document YAML streams (separated by column-0 `...` / `---` document boundaries outside quotes and block
// scalars), completed documents are validated/processed and released immediately as windows arrive (`p.keep` advances
// past each sealed document), keeping only the currently open document buffered so memory stays bounded while results,
// faults, budgets, and partial trees match whole-text reads.

@(private)
Piece :: struct {
	using state:  hook.Piece_State,
	pos:          u64,
	scanned:      u64,
	next_probe:   u64,
	doc_close:    u64,
	doc_done:     bool,
	probe_failed: bool,
}

@(private)
last_line_start_in :: proc "contextless" (text: []u8, lo, to: u64) -> u64 #no_bounds_check {
	if to <= lo { return lo }
	if nl := kernel.last_index_byte(text[lo:to], '\n'); nl >= 0 { return lo + u64(nl) + 1 }
	return lo
}

// Checks whether `text[max(doc_lo, scan_from):to]` contains a candidate column-0 `...` line
// (terminated by `\n`) or a `---` + whitespace/break marker past `doc_lo`.
@(private = "file")
has_doc_boundary :: proc "contextless" (text: []u8, doc_lo, scan_from, to: u64) -> bool #no_bounds_check {
	if to <= doc_lo + 3 { return false }
	ls := last_line_start_in(text, doc_lo, min(scan_from, to))
	for ls < to {
		nl := kernel.index_byte(text[ls:to], '\n')
		has_nl := nl >= 0
		if ls + 3 < to {
			if m := marker_slice_at(text[:to], ls); m != 0 {
				if m == '.' && has_nl { return true }
				if m == '-' && ls > doc_lo { return true }
			}
		}
		if !has_nl { break }
		ls += u64(nl) + 1
	}
	return false
}

// Advances `pos` past complete ASCII blank, `# comment`, or `...` lines in a single-document tail so trailing
// comments and markers across windows stay O(1) memory while keeping UTF-8 and control-char fault behavior.
@(private = "file")
skip_tail_safe :: proc "contextless" (text: []u8, pos, to: u64) -> u64 #no_bounds_check {
	cur := pos
	for cur < to {
		nl := kernel.index_byte(text[cur:to], '\n')
		if nl < 0 { break }
		line_end := cur + u64(nl)
		end := line_end
		if end > cur && text[end - 1] == '\r' { end -= 1 }
		// Reject lone CR or non-ASCII/control bytes so the parser validates them.
		ok := true
		for p := cur; p < end; p += 1 {
			c := text[p]
			if !((c >= 0x20 && c < 0x7f) || c == '\t') { ok = false; break }
		}
		if !ok { break }
		i := cur
		for i < end && (text[i] == ' ' || text[i] == '\t') { i += 1 }
		if i == end || text[i] == '#' {
			cur = line_end + 1
			continue
		}
		if i == cur && marker_slice_at(text[:end], cur) == '.' {
			j := cur + 3
			for j < end && (text[j] == ' ' || text[j] == '\t') { j += 1 }
			if j == end || text[j] == '#' {
				cur = line_end + 1
				continue
			}
		}
		break
	}
	return cur
}

@(private)
piece_read :: proc(
	src: []u8,
	$S: Spec,
	opts: Options,
	h: ^$H,
	regs: ^hook.Regs,
	allocator: runtime.Allocator,
	ctx: ^runtime.Context,
	$on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action),
	allow_empty := false,
	check_tail := true,
	allow_complex := false,
) -> (root_close: u64, err: tape.Error, tolerated: bool) {
	context = ctx^
	p := opts.pieces
	s, text, to, e := hook.piece_begin(p, Piece, hook.piece_release, src)
	if e != nil {
		return 0, e, false
	}

	if !s.started {
		s.started = true
		s.steps = tape.read_steps(opts)
		s.pos = 0
		s.scanned = 0
	}

	// Multi-document stream validation (`validate_pieces`): stream and release each sealed document incrementally.
	when H == hook.No_Hooks {
		if allow_empty && !check_tail {
			if !p.last {
				for !s.probe_failed && to >= s.next_probe && has_doc_boundary(text, s.pos, s.scanned, to) {
					sealed, _, curable, end_pos, next_steps := probe_sealed_doc(text, s.pos, S, true, opts, s.steps, true, allocator, ctx)
					if !curable {
						s.probe_failed = true
						break
					}
					if !sealed || end_pos <= s.pos {
						s.next_probe = to + max(64, (to - s.pos) / 2)
						s.scanned = last_line_start_in(text, s.pos, to)
						break
					}
					s.steps = next_steps
					s.pos = end_pos
					s.scanned = end_pos
					s.next_probe = end_pos
				}
				s.scanned = max(s.scanned, last_line_start_in(text, s.pos, to))
				p.more, p.at, p.keep, p.open = true, to, s.pos, nil
				return 0, nil, false
			}
			p.more, p.at, p.keep, p.open = false, to, to, nil
			return validate_stream_from(text, s.pos, s.steps, S, true, opts, h, regs, allocator, ctx)
		}
	}

	// Single-document streaming (`build`, `find`, `scan`, `walk`, `walk_next`):
	// once document 1 is sealed at an explicit `...` / `---` boundary, walk it immediately and advance `p.keep` past it.
	if !s.doc_done && !p.last {
		if !s.probe_failed && to >= s.next_probe && has_doc_boundary(text, s.pos, s.scanned, to) {
			sealed, found, curable, _, _ := probe_sealed_doc(text, s.pos, S, true, opts, s.steps, allow_complex, allocator, ctx)
			if !curable {
				s.probe_failed = true
			} else if sealed && found {
				end_pos: u64
				stopped: bool
				rc, werr, tol := walk_text(text, S, true, opts, h, regs, allocator, ctx, on, s.pos, allow_empty, false, allow_complex, &end_pos, nil, &stopped)
				s.regs = regs^
				if werr != nil || stopped || !check_tail {
					p.more, p.at, p.keep, p.open = false, to, to, nil
					return rc, werr, tol
				}
				s.doc_done = true
				s.doc_close = rc
				when H == build.Scanner {
					if he := build.scanner_hold_upto(h, regs^, text[:end_pos]); he != nil {
						p.more, p.at, p.keep, p.open = false, to, to, nil
						return rc, he, tol
					}
				}
				s.pos = skip_tail_safe(text, end_pos, to)
				s.scanned = s.pos
				s.next_probe = s.pos
				p.more, p.at, p.keep, p.open = true, to, s.pos, nil
				return rc, nil, tol
			} else {
				s.next_probe = to + max(64, (to - s.pos) / 2)
			}
		}
		s.scanned = last_line_start_in(text, s.pos, to)
		p.more, p.at, p.keep, p.open = true, to, s.pos, nil
		return 0, nil, false
	}

	if s.doc_done {
		if !p.last {
			s.pos = skip_tail_safe(text, s.pos, to)
			p.more, p.at, p.keep, p.open = true, to, s.pos, nil
			return s.doc_close, nil, false
		}
		p.more, p.at, p.keep, p.open = false, to, to, nil
		if check_tail {
			if terr := check_tail_from(text, s.pos, S, opts, allow_complex, allocator, ctx); terr != nil {
				return s.doc_close, terr, false
			}
		}
		return s.doc_close, nil, false
	}

	p.more, p.at, p.keep, p.open = false, to, to, nil
	rc, werr, tol := walk_text(text, S, true, opts, h, regs, allocator, ctx, on, s.pos, allow_empty, check_tail, allow_complex)
	s.regs = regs^
	return rc, werr, tol
}

@(private)
validate_pieces :: proc(src: []u8, $S: Spec, opts: Options, allocator: runtime.Allocator) -> tape.Error {
	walk :: proc(src: []u8, opts: Options, h: ^hook.No_Hooks, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return piece_read(src, S, opts, h, regs, a, ctx, hook.no_hook, allow_empty = true, check_tail = false, allow_complex = false)
	}
	return build.read_validate_pieces(src, &FORMATS[S], opts, allocator, Piece, walk)
}

@(private)
build_pieces :: proc(src: []u8, $S: Spec, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	walk :: proc(src: []u8, opts: Options, h: ^build.Builder, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		return piece_read(src, S, opts, h, regs, a, ctx, build.builder_hook_facts)
	}
	doc, err := build.read_build_pieces(src, &FORMATS[S], &RULES, opts, caller, Piece, walk, build.builder_finish_dups, build.builder_finish_dups)
	return spelled_present(doc, err, dialect_of(opts) == .Yaml_1_1)
}

@(private)
scan_pieces :: proc(src: []u8, demand: ^tape.Demand, $S: Spec, read: tape.Read_Options, opts: Options, caller: runtime.Allocator) -> (tape.Document, tape.Error) {
	walk :: proc(src: []u8, opts: Options, h: ^build.Scanner, regs: ^hook.Regs, a: runtime.Allocator, ctx: ^runtime.Context) -> (u64, tape.Error, bool) {
		h.scattered = true
		return piece_read(src, S, opts, h, regs, a, ctx, build.scanner_hook)
	}
	doc, err := build.read_scan_pieces(src, demand, &FORMATS[S], read, opts, caller, Piece, walk)
	return spelled_present(doc, err, dialect_of(opts) == .Yaml_1_1)
}
