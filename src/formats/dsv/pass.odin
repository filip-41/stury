package dsv

import "base:intrinsics"
import "stury:lib/base/kernel"
import "stury:lib/base/spell"
import "stury:lib/core/hook"
import "stury:lib/core/tape"

// The walk of a delimited text, in 64-byte blocks. A block is reduced to masks of its delimiter, LF, CR and quote
// bytes. `prefix_xor` of the quote mask marks the bytes inside quoted cells, and every later test is a bit test on a
// mask: quote placement, a CR that no LF follows, the delimiters and LFs that are the text's rather than a cell's, and
// the delimiters between two LFs, which count a record's cells for the width check. UTF-8 is checked a block at a
// time, on a block that is not all ASCII or that follows a block that left a sequence open. A hooked walk turns the
// same masks into tokens (tokens.odin). A validate compiles the pass with `EMIT` false, which leaves out the token
// code and the header's keys.

// Walks `src` from `lo` in 64-byte blocks and returns the walk's result. With `EMIT` false the token code is compiled
// out, for a validate. With `COMMENTS` false the comment-line code is compiled out. `T` is the kernel tier the
// instance is built for. `w.keys` and `w.width` are read as `Pass` says.
@(private)
pass :: #force_inline proc "contextless" (w: ^Pass($S, $H, $LAX, $C), src: []u8, lo: u64, opts: Pass_Options, hs: ^hook.Regs, $on: proc "contextless" (h: ^H, s: hook.Regs, t: tape.Token) -> (hook.Regs, hook.Action), $EMIT: bool, $COMMENTS: bool, $T: kernel.Tier) -> hook.Walk_Result {
	PIECE :: PIECE_WINDOW <= C
	base := raw_data(src)
	n := len(src)
	delim := w.delim

	pos, resumed := piece_resumes(w, PIECE)
	if !resumed {
		pos = int(spell.text_start(src, lo))
		w.rec_lo, w.field_lo = pos, pos
		when EMIT {
			// The text's opening `Array` token, at `lo` with `n` 0. Kept inline in `pass_default` (`!COMMENTS`) so no
			// prologue call steals callee-saved registers from its block loop.
			when COMMENTS {
				if r, done := open_text_with(as_lax(w), src, lo, opts, hs, on); done {
					return r
				}
			} else {
				if r, done := open_text(w, src, lo, opts, hs, on); done {
					return r
				}
			}
		} else when LAX {
			// The text's `Array` is the first container the budget counts.
			if !w.opened {
				w.steps[0] -= 1
			}
		}
	}

	// With tokens, each block's tokens are read as soon as its masks are made. The masks a block leaves for the next are
	// read from `w` and written back before its tokens, which read `w.quoted`, so they hold no register across the token
	// code. The token reader's state, and without tokens the masks, are locals across the whole pass, written back to `w`
	// when the block loop ends. With `PIECE`, the loop stops at `stop` (`n - (PIECE_AHEAD - 1)`) so the block loop
	// runs without per-block piece-window branches.
	stop := n
	when PIECE {
		more_piece := false
		piece := w.piece[0]
		if piece != nil && piece.more {
			more_piece = true
			stop = max(pos, n - (PIECE_AHEAD - 1))
		}
		when H == hook.No_Hooks {
			piece_open := w.open
			piece_hdr := w.in_header
			piece_recs := u64(0)
		}
	}
	for pos < stop {
		fault := -1
		kind := tape.Fault_Kind.Bad_Char
		detail := Detail.None
		one_end := -1
		window_end := false
		_ = window_end
		when EMIT {
			t := Token_State{field_lo = w.field_lo, cells = w.cells, carry = w.field_esc, regs = hs^}
		} else {
			in_quote, start, close, last_cr, quoted, prev_high := w.in_quote, w.start, w.close, w.cr, w.quoted, w.prev_high
			rs := cells_start(w)
		}
		for pos < stop {
			when EMIT {
				in_quote, start, close, last_cr, quoted, prev_high := w.in_quote, w.start, w.close, w.cr, w.quoted, w.prev_high
			}
			when LAX {
				if piece_holds(w, pos, n) {
					window_end = true
					break
				}
			}
			rem := n - pos
			b: kernel.Block
			valid: u64
			if rem >= 64 {
				b = kernel.load(base[pos:])
				valid = ~u64(0)
			} else {
				// The last block is partial and zero-padded. A zero byte is no delimiter, no quote and ASCII, and
				// `valid` clears the mask bits past the text's end.
				b = kernel.load_padded(src, pos)
				valid = u64(1) << u64(rem) - 1
			}

			seps, lfs, clfs: u64
			bs: u64
			cb: u64
			_ = cb
			when PIECE && H == hook.No_Hooks {
				blk_cr, blk_prev_cr := u64(0), last_cr
			}
			when S == .Csv {
				when !COMMENTS {
					if !quoted {
						q_blk := kernel.eq(b, '"')
						cr_blk := kernel.eq(b, '\r')
						if intrinsics.expect(last_cr == 0 && !kernel.any_lane(kernel.either(q_blk, cr_blk)), true) {
							m := kernel.pack_n([2]kernel.Block{kernel.eq(b, delim), kernel.eq(b, '\n')})
							seps = m[0] | m[1]
							lfs = m[1]
							start = seps >> 63
						} else {
							m := kernel.pack_n([4]kernel.Block{q_blk, kernel.eq(b, delim), kernel.eq(b, '\n'), cr_blk})
							q, d, nl, crm := m[0], m[1], m[2], m[3]
							if q == 0 {
								when PIECE && H == hook.No_Hooks {
									blk_cr = crm
								}
								seps, lfs, start, last_cr, fault = csv_unquoted_block(d, nl, crm, last_cr, pos)
							} else {
								quoted = true
								cr: u64
								seps, lfs, cr, bs, in_quote, start, close, last_cr, fault = csv_quoted_block(T, EMIT, q, d, nl, crm, valid, in_quote, start, close, last_cr, pos, opts.tolerate, &w.tolerated)
								when PIECE && H == hook.No_Hooks {
									blk_cr = cr
								} else {
									_ = cr
								}
							}
						}
					} else {
						m := kernel.pack_n([4]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, delim), kernel.eq(b, '\n'), kernel.eq(b, '\r')})
						q, d, nl, crm := m[0], m[1], m[2], m[3]
						cr: u64
						seps, lfs, cr, bs, in_quote, start, close, last_cr, fault = csv_quoted_block(T, EMIT, q, d, nl, crm, valid, in_quote, start, close, last_cr, pos, opts.tolerate, &w.tolerated)
						when PIECE && H == hook.No_Hooks {
							blk_cr = cr
						} else {
							_ = cr
						}
					}
				} else {
					m := kernel.pack_n([4]kernel.Block{kernel.eq(b, '"'), kernel.eq(b, delim), kernel.eq(b, '\n'), kernel.eq(b, '\r')})
					q, d, nl, crm := m[0], m[1], m[2], m[3]
					// A comment line's bytes are text: they make no separator, open no quoted cell and hold no CR, and its
					// LF still ends the line. Each run is cleared from `q`, `d` and `crm` before the next line start is
					// judged, so a quote in a comment line does not flip the quoted-cell state.
					if intrinsics.expect(opts.comment != 0, false) {
						if w.in_comment != 0 {
							run, lf := comment_span(nl, 0, true)
							cb |= run
							clfs |= lf
							q &= ~run
							d &= ~run
							crm &= ~run
						}
						cleared_bare: u64
						remaining := ((nl << 1) | w.line) & kernel.pack(kernel.eq(b, opts.comment))
						for remaining != 0 {
							s := remaining & -remaining
							remaining &~= s
							if quoted || q != 0 {
								if .Bare_Quote in opts.tolerate {
									cleared_bare |= clear_bare_before(T, &q, d | nl, in_quote, start, close, s)
								}
								if s & (kernel.prefix_xor(T, q) ~ in_quote) != 0 {
									continue
								}
							}
							run, lf := comment_span(nl, s, false)
							cb |= run
							clfs |= lf
							q &= ~run
							d &= ~run
							crm &= ~run
						}
						w.in_comment = cb >> 63
						w.line = nl >> 63
						if !quoted && q == 0 {
							seps, lfs, start, last_cr, fault = csv_unquoted_block(d, nl, crm, last_cr, pos)
						} else {
							quoted = true
							cr: u64
							seps, lfs, cr, bs, in_quote, start, close, last_cr, fault = csv_quoted_block(T, EMIT, q, d, nl, crm, valid, in_quote, start, close, last_cr, pos, opts.tolerate, &w.tolerated)
							_ = cr
						}
						if cleared_bare != 0 && (fault < 0 || pos + int(intrinsics.count_trailing_zeros(cleared_bare)) < fault) {
							w.tolerated = true
						}
					} else if !quoted && q == 0 {
						seps, lfs, start, last_cr, fault = csv_unquoted_block(d, nl, crm, last_cr, pos)
					} else {
						quoted = true
						cr: u64
						seps, lfs, cr, bs, in_quote, start, close, last_cr, fault = csv_quoted_block(T, EMIT, q, d, nl, crm, valid, in_quote, start, close, last_cr, pos, opts.tolerate, &w.tolerated)
						_ = cr
					}
				}
			} else {
				cr_blk := kernel.eq(b, '\r')
				d, nl, crm: u64
				if intrinsics.expect(last_cr == 0 && !kernel.any_lane(cr_blk), true) {
					m := kernel.pack_n([2]kernel.Block{kernel.eq(b, delim), kernel.eq(b, '\n')})
					d, nl = m[0], m[1]
				} else {
					m := kernel.pack_n([3]kernel.Block{kernel.eq(b, delim), kernel.eq(b, '\n'), cr_blk})
					d, nl, crm = m[0], m[1], m[2]
				}
				when S == .Tsv {
					// A block with no backslash holds no escaped cell, so the mask is packed only for a block that
					// holds one.
					bsm := kernel.eq(b, '\\')
					if kernel.any_lane(bsm) {
						bs = kernel.pack(bsm)
					}
				}
				seps = d | nl
				lfs = nl
				// A comment line's bytes are text, its LF ends the line, and a backslash in it opens no escape.
				when COMMENTS {
					if intrinsics.expect(opts.comment != 0, false) {
						starts := ((nl << 1) | w.line) & kernel.pack(kernel.eq(b, opts.comment))
						cb, clfs = comment_span(nl, starts, w.in_comment != 0)
						d &= ~cb
						crm &= ~cb
						bs &= ~cb
						seps = d | nl
						w.in_comment = cb >> 63
						w.line = nl >> 63
					}
				}
				if intrinsics.expect(last_cr != 0 || crm != 0, false) {
					when PIECE && H == hook.No_Hooks {
						blk_cr = crm
					}
					fault, last_cr = check_cr_fault(last_cr, crm, nl, pos)
				}
				when S == .Tsv {
					// A backslash must open one of the five escapes. Any other byte after it is a `.Bad_Escape` fault
					// at the backslash.
					if bs != 0 || w.esc != 0 {
						if at := escape_fault(T, b, bs, pos, &w.esc); at >= 0 && (fault < 0 || at < fault) {
							fault, kind = at, .Bad_Escape
						}
					}
				}
			}
			_ = bs

			// The record a one-record pass reads ends at the block's first LF: the masks and faults past it are the
			// next record's.
			when ONE_RECORD <= C {
				if lfs != 0 {
					k := int(intrinsics.count_trailing_zeros(lfs))
					one_end = pos + k
					keep := ~u64(0) >> u64(63 - k)
					seps &= keep
					lfs &= keep
					if fault > one_end {
						fault = -1
					}
				}
			}

			// UTF-8 is checked on a block with a byte past 0x7F, and on an ASCII block only when the block before left
			// a sequence open. Under `.Invalid_Utf8` a block whose check fails is read for the leads of its ill-formed
			// sequences, as the mask `ill`, and `ill_back` is the lead of one that starts in the block before and that
			// this block's check found. The tolerance is for cells: an ill-formed sequence in a comment line is still a
			// fault, as it is in a JSONC comment.
			ill: u64
			ill_back := -1
			if kernel.utf8_next(T, b, kernel.is_ascii(b), &w.utf8, &prev_high) && !kernel.utf8_clean(T, w.utf8) {
				if .Invalid_Utf8 not_in opts.tolerate {
					// A sequence the text cuts short is reported at the text's end, after a quoted cell the text leaves
					// open, so a block padded past the end does not report it first.
					if at, k, dd := utf8_fault(src, int(lo), pos); at >= 0 && k != .Truncated && (fault < 0 || at < fault) && (one_end < 0 || at <= one_end) {
						fault, kind, detail = at, k, dd
					}
				} else {
					// Clears the error state, so the next block's check reports that block's errors only.
					w.utf8.err = {}
					when EMIT || COMMENTS {
						ill, ill_back = ill_leads(base, int(lo), pos, n)
					}
					when COMMENTS {
						if at, k, dd := comment_utf8_fault(src, pos, ill, ill_back, cb | clfs); at >= 0 && (fault < 0 || at < fault) && (one_end < 0 || at <= one_end) {
							fault, kind, detail = at, k, dd
						}
					}
					w.tolerated = true
				}
			}

			_, _ = ill, ill_back

			when EMIT {
				w.in_quote, w.start, w.close, w.cr, w.quoted, w.prev_high = in_quote, start, close, last_cr, quoted, prev_high
			}

			// A fault ends the read at its byte, and the separators past it are cleared, so no record that reaches it
			// is counted and no cell of one is read.
			if fault >= 0 {
				cut := u64(1) << u64(max(fault - pos, 0)) - 1
				seps &= cut
				lfs &= cut
				clfs &= cut
			}

			when EMIT {
				// A block that holds an ill-formed sequence, or that a cell holding one is open across, reads its
				// cells' spellings through a cold instance, so the clean instance holds no test of them.
				if .Invalid_Utf8 in opts.tolerate && (ill != 0 || ill_back >= 0 || w.open_ill) {
					given := t
					r, done := lax_block_tokens(COMMENTS, as_lax(w), src, opts, &given, quoted, pos, seps, lfs, bs, clfs, ill, ill_back, on)
					t = given
					if done {
						hs^ = t.regs
						return r
					}
				} else if r, done := block_tokens(false, COMMENTS, w, src, opts, &t, quoted, pos, seps, lfs, bs, clfs, 0, -1, on); done {
					hs^ = t.regs
					return r
				}
			} else {
				when PIECE && H == hook.No_Hooks {
					pre_rec_lo := w.rec_lo
				}
				if r, done := read_cells(COMMENTS, w, &rs, base, pos, seps, lfs, clfs); done {
					w.in_quote, w.start, w.close, w.cr, w.quoted, w.prev_high = in_quote, start, close, last_cr, quoted, prev_high
					cells_end(w, &rs)
					return r
				}
				when PIECE && H == hook.No_Hooks {
					if more_piece {
						if lfs != 0 {
							start_mask := u64(1) << u64(pre_rec_lo - pos) if pre_rec_lo >= pos && pre_rec_lo < pos + 64 else 0
							start_or_nl := (lfs << 1) | start_mask
							cr_before := (blk_cr << 1) | (blk_prev_cr & 1)
							empty := start_or_nl | ((start_or_nl << 1) & cr_before)
							if pre_rec_lo == pos - 1 && blk_prev_cr != 0 {
								empty |= 1
							}
							recs := u64(intrinsics.count_ones(lfs & ~empty))
							if recs != 0 {
								piece_recs += recs - u64(piece_open || piece_hdr)
								piece_hdr = false
							}
							piece_open = false
						}
						if w.cells > 0 {
							if !piece_open && !piece_hdr {
								piece_recs += 1
							}
							piece_open = true
						}
					}
				}
			}
			if fault >= 0 {
				break
			}
			when ONE_RECORD <= C {
				if lfs != 0 {
					break
				}
			}
			when size_of(int) == 4 {
				if rem < 64 {
					pos = n
					break
				}
			}
			pos += 64
		}
		when EMIT {
			w.field_lo, w.cells, w.field_esc = t.field_lo, t.cells, t.carry
			hs^ = t.regs
		} else {
			w.in_quote, w.start, w.close, w.cr, w.quoted, w.prev_high = in_quote, start, close, last_cr, quoted, prev_high
			cells_end(w, &rs)
		}
		if fault >= 0 {
			// A mask fault names its rule by its byte: a CR with no LF, a quote in an unquoted cell, else a byte after
			// a closing quote.
			if kind == .Bad_Char && detail == .None {
				detail = .Bare_Quote if base[fault] == '"' else .Lone_Cr if base[fault] == '\r' else .After_Quote
			}
			return hook.bad(fault, kind, detail)
		}
		when ONE_RECORD <= C {
			if one_end >= 0 {
				return hook.walk_result(u64(one_end + 1), 0)
			}
		}
		when LAX {
			if window_end {
				return piece_stop(w, pos)
			}
		}
	}
	when LAX {
		if piece_holds(w, pos, n) {
			return piece_stop(w, pos)
		}
	} else when PIECE {
		if more_piece && n - pos < PIECE_AHEAD {
			when H == hook.No_Hooks {
				w.open, w.in_header = piece_open, piece_hdr
				piece.records += piece_recs
			}
			return piece_stop(w, pos)
		}
	}

	// Faults that only the text's end shows, in text order: a CR or backslash left open by the last block, a quoted
	// cell never closed, a UTF-8 sequence left open, then the last cell's width.
	if w.cr != 0 {
		return hook.bad(n - 1, .Bad_Char, Detail.Lone_Cr)
	}
	when S == .Tsv {
		if w.esc != 0 {
			return hook.bad(n - 1, .Bad_Escape, Detail.None)
		}
	}
	// An unclosed quoted cell is a `Truncated` fault at its opening quote. A sequence ill-formed before the end, as a
	// lead the last block ends on that no sequence starts with, is a fault of that block and comes first.
	when S == .Csv {
		if w.in_quote != 0 {
			if w.prev_high && !kernel.utf8_ok(w.utf8) && .Invalid_Utf8 not_in w.tolerate {
				if at, k, d := utf8_fault(src, int(lo), n); at >= 0 && k != .Truncated {
					return hook.bad(at, k, d)
				}
			}
			return hook.bad(scan_record(src, w.rec_lo, 0, S, delim).quote, .Truncated, Detail.Open_Quote)
		}
	}
	if w.prev_high && !kernel.utf8_ok(w.utf8) {
		comment_open := false
		when COMMENTS {
			comment_open = w.in_comment != 0
		}
		if .Invalid_Utf8 not_in w.tolerate || comment_open {
			if at, k, d := utf8_fault(src, int(lo), n); at >= 0 {
				return hook.bad(at, k, d)
			}
		}
		w.tolerated = true
		when EMIT {
			_, back := ill_leads(base, int(lo), n, n)
			if back >= w.field_lo {
				w.open_ill = true
			}
		}
	}
	when EMIT {
		if u64(n - w.field_lo) > u64(max(u32)) {
			return hook.bad(w.field_lo, .Too_Wide, Detail.None)
		}
	}

	// The record the text ends in, when no LF ends it. A text that ends inside a comment line ends in no record: the
	// whole last line is a comment whether or not it has a line end.
	last := w.rec_lo < n
	when COMMENTS {
		last = last && w.in_comment == 0
		when EMIT {
			if w.in_comment != 0 && w.rec_lo < n && w.held == 0 && w.rec_lo >= w.given {
				w.held = w.rec_lo + 1
			}
		}
	}
	if last {
		when EMIT {
			when COMMENTS {
				if r, done := read_last_tokens_with(as_lax(w), src, opts, hs, on); done {
					return r
				}
			} else {
				if r, done := read_last_tokens(w, src, opts, hs, on); done {
					return r
				}
			}
		} else {
			when LAX {
				// A record wider than the first faults before it opens its container.
				if w.in_header || w.width == 0 || w.cells + 1 <= w.width || .Ragged in w.tolerate {
					if r, done := step_record(w, w.rec_lo); done {
						return r
					}
				}
			}
			if fault, wide := record_width(w, w.cells + 1, &w.width); fault {
				return hook.bad(w.rec_lo, .Bad_Width, Detail.Too_Many if wide else Detail.Too_Few)
			}
		}
	}

	when EMIT {
		when COMMENTS {
			if r, done := close_text_with(as_lax(w), src, opts.comment, n, hs, on); done {
				return r
			}
		} else {
			if r, done := close_text(w, src, opts.comment, n, hs, on); done {
				return r
			}
		}
	}
	return hook.walk_result(u64(n), 0)
}
