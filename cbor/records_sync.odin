package cbor

import "stury:lib/base/kernel"
import "stury:lib/core/tape"
import "stury:lib/ops/build"

// Speculative boundary synchronization and window planning for `.Concatenated` CBOR sequences (RFC 8742).

@(private = "file")
CONCAT_GUESS_BYTES :: 4096
@(private = "file")
CONCAT_WARM_BYTES :: 256
@(private = "file")
CONCAT_WARM_TRIES :: 16
@(private = "file")
CONCAT_PROBE_MIN_BYTES :: 8192
@(private = "file")
CONCAT_PROBE_MAX_BYTES :: 65536
@(private = "file")
CONCAT_SKIP_DEPTH :: 256

@(private = "file")
is_cbor_container :: #force_inline proc "contextless" (b: u8, $S: Spec) -> bool {
	return (b >> 5 | 1) == 5 && (b & 31 <= 27 || (S == .Cbor && b & 31 == 31))
}

// Header-only single-item skipper for `.Concatenated` boundary synchronization and record counting, bounded by `lim`.
// Returns `(end, true)` only when a complete top-level item starting at `pos` closes cleanly within `src[:lim]`.
@(private = "file")
skip_one_item :: proc "contextless" (src: []u8, pos, lim: u64, $S: Spec) -> (u64, bool) #no_bounds_check {
	STRICT :: S != .Cbor
	i, d, top := pos, u64(0), u64(0)
	stack: [CONCAT_SKIP_DEPTH]u64 = ---
	for {
		if i >= lim {
			return 0, false
		}
		b := src[i]
		ai := b & 31
		key_due := key_is_due(top)
		if key_due && b - 0x80 < 0x7f {
			return 0, false
		}
		switch Class(u8(CLASS[b]) & 15) {
		case .Int:
			_, hl, ok := pass_head(src[:lim], i, ai, STRICT)
			if !ok {
				return 0, false
			}
			i += hl
		case .Bytes, .Text:
			arg, hl, ok := pass_head(src[:lim], i, ai, STRICT)
			if !ok || arg > lim - i - hl {
				return 0, false
			}
			i += hl + arg
		case .Array, .Map:
			arg, hl, ok := pass_head(src[:lim], i, ai, STRICT)
			pair := u64(b >> 5) & 1
			if !ok || arg > (lim - i - hl) >> pair || d >= CONCAT_SKIP_DEPTH {
				return 0, false
			}
			i += hl
			stack[d] = top
			d += 1
			top = frame_of(arg, pair)
			if arg != 0 {
				continue
			}
		case .Indefinite_Container:
			if STRICT || d >= CONCAT_SKIP_DEPTH {
				return 0, false
			}
			pair := u64(b >> 5) & 1
			i += 1
			stack[d] = top
			d += 1
			top = indefinite_frame(pair)
			continue
		case .False, .True, .Null, .Simple:
			i += 1
		case .Simple_8:
			if i + 2 > lim || src[i + 1] < 32 {
				return 0, false
			}
			i += 2
		case .Float:
			wide := u64(1) << (ai - 24)
			if i + 1 + wide > lim {
				return 0, false
			}
			i += 1 + wide
		case .Tag:
			tag, hl, ok := pass_head(src[:lim], i, ai, STRICT)
			if !ok || i + hl >= lim {
				return 0, false
			}
			i += hl
			if tag >= 2 && tag <= 5 {
				r := folded(src[:lim], i, tag, STRICT)
				if r.fault != 0 {
					return 0, false
				}
				i = r.end
				break
			}
			if d >= CONCAT_SKIP_DEPTH {
				return 0, false
			}
			stack[d] = top
			d += 1
			top = FLAG_TAG | 1
			continue
		case .Indefinite_String:
			if STRICT {
				return 0, false
			}
			major := b >> 5
			i += 1
			for {
				if i >= lim {
					return 0, false
				}
				if src[i] == 0xff {
					i += 1
					break
				}
				cai := src[i] & 31
				if src[i] >> 5 != major || cai > 27 {
					return 0, false
				}
				arg, hl, ok := read_head(src[:lim], i, cai)
				if !ok || arg > lim - i - hl {
					return 0, false
				}
				i += hl + arg
			}
		case .Break:
			if break_refused(top) {
				return 0, false
			}
			i += 1
			top = top & ~COUNT_MASK | 1
		case .Reserved:
			return 0, false
		}
		for d > 0 {
			top -= 1
			if top & COUNT_MASK != 0 {
				break
			}
			d -= 1
			top = stack[d]
		}
		if d == 0 {
			return i, true
		}
	}
}

// Stream shape sampled from the first few records at `pos` to guide bounded speculative boundary guessing.
@(private)
Concat_Hint :: struct {
	lead:        u8,
	major:       u8,
	same_lead:   bool,
	same_major:  bool,
	avg_bytes:   u64,
	probe_bytes: u64,
}

@(private)
sample_concat_hint :: proc "contextless" (src: []u8, pos: u64, $S: Spec) -> (h: Concat_Hint) #no_bounds_check {
	n := u64(len(src))
	h.probe_bytes = CONCAT_PROBE_MIN_BYTES
	if pos >= n {
		return
	}
	lead := src[pos]
	major := lead >> 5
	h.lead = lead
	h.major = major
	same_lead := true
	same_major := true
	p := pos
	samples := u64(0)
	max_rec := u64(0)
	for p < n && samples < 4 {
		b := src[p]
		if b != lead {
			same_lead = false
		}
		if b >> 5 != major {
			same_major = false
		}
		next, ok := skip_one_item(src, p, n, S)
		if !ok {
			break
		}
		rec_len := next - p
		if rec_len > max_rec {
			max_rec = rec_len
		}
		p = next
		samples += 1
	}
	if samples > 0 {
		h.avg_bytes = max((p - pos) / samples, 1)
		h.probe_bytes = clamp(max_rec * 8, CONCAT_PROBE_MIN_BYTES, CONCAT_PROBE_MAX_BYTES)
	}
	if samples >= 2 {
		h.same_lead = same_lead
		h.same_major = same_major
	}
	return
}

@(private = "file")
warm_top_items_sync :: proc "contextless" (src: []u8, from, stop, budget: u64, $S: Spec) -> (u64, bool) #no_bounds_check {
	n := u64(len(src))
	warm_to := min(from + CONCAT_WARM_BYTES, stop)
	p := from
	for p < warm_to {
		lim := min(p + budget, n)
		next, ok := skip_one_item(src, p, lim, S)
		if !ok {
			return 0, false
		}
		p = next
	}
	return p, p > from
}

// Guesses a synchronized top-level item boundary in `src[cut:stop]`. Bounds every speculative item skip by
// `hint.probe_bytes` so random `0x99`/`0x9a`/`0x9f` bytes inside numeric payloads fail in O(1) instead of scanning to
// EOF, and returns the synchronized start of the second verified item (`p1`) so false prefixes and trailing inner
// containers never lock on.
@(private)
guess_top_start :: proc "contextless" (src: []u8, cut, stop: u64, hint: Concat_Hint, $S: Spec) -> u64 #no_bounds_check {
	n := u64(len(src))
	end := min(cut + CONCAT_GUESS_BYTES, stop)
	budget := hint.probe_bytes

	// Tier 1: homogeneous lead container byte (e.g. `0xa8` fixed-field maps) via SIMD `index_byte`.
	if hint.same_lead && is_cbor_container(hint.lead, S) {
		scan := cut
		tries := 0
		for scan < end {
			idx := kernel.index_byte(src[scan:end], hint.lead)
			if idx < 0 {
				break
			}
			at := scan + u64(idx)
			p1, ok1 := skip_one_item(src, at, min(at + budget, n), S)
			if ok1 {
				if p1 >= n {
					return at
				}
				if src[p1] == hint.lead {
					p2, ok2 := skip_one_item(src, p1, min(p1 + budget, n), S)
					if ok2 && (p2 >= n || src[p2] == hint.lead) {
						return p1 if p1 < stop else at
					}
				}
			}
			tries += 1
			if tries == CONCAT_WARM_TRIES {
				break
			}
			scan = at + 1
		}
	}

	// Tier 2: homogeneous container major type (all maps or all arrays with varying lengths).
	if hint.same_major && (hint.major == 4 || hint.major == 5) {
		tries := 0
		for at := cut; at < end; at += 1 {
			b := src[at]
			if b >> 5 == hint.major && is_cbor_container(b, S) {
				p1, ok1 := skip_one_item(src, at, min(at + budget, n), S)
				if ok1 {
					if p1 >= n {
						return at
					}
					b1 := src[p1]
					if b1 >> 5 == hint.major && is_cbor_container(b1, S) {
						p2, ok2 := skip_one_item(src, p1, min(p1 + budget, n), S)
						if ok2 && (p2 >= n || (src[p2] >> 5 == hint.major && is_cbor_container(src[p2], S))) {
							if p2 >= min(at + CONCAT_WARM_BYTES, stop) {
								return p1 if p1 < stop else at
							}
							if _, wok := warm_top_items_sync(src, p2, stop, budget, S); wok {
								return p1 if p1 < stop else at
							}
						}
					}
				}
				tries += 1
				if tries == CONCAT_WARM_TRIES {
					break
				}
			}
		}
	}

	// Tier 3: general container or scalar fallback.
	if hint.major == 4 || hint.major == 5 || hint.avg_bytes == 0 {
		fallback := u64(0)
		fallback_p1 := u64(0)
		tries := 0
		for at := cut; at < end; at += 1 {
			if is_cbor_container(src[at], S) {
				p1, ok1 := skip_one_item(src, at, min(at + budget, n), S)
				if ok1 {
					if p1 >= stop || is_cbor_container(src[p1], S) {
						if p1 >= min(at + CONCAT_WARM_BYTES, stop) {
							return p1 if p1 < stop else at
						}
						if _, wok := warm_top_items_sync(src, p1, stop, budget, S); wok {
							return p1 if p1 < stop else at
						}
					} else if fallback == 0 {
						fallback, fallback_p1 = at, p1
					}
				}
				tries += 1
				if tries == CONCAT_WARM_TRIES {
					break
				}
			}
		}
		if fallback != 0 {
			if p_sync, wok := warm_top_items_sync(src, fallback_p1, stop, budget, S); wok {
				return p_sync if p_sync < stop else fallback
			}
		}
	}

	scalar_tries := min(u64(8), stop - cut) if stop > cut else u64(0)
	for t in 0 ..< scalar_tries {
		if p_sync, wok := warm_top_items_sync(src, cut + t, stop, budget, S); wok {
			return p_sync if p_sync < stop else cut + t
		}
	}
	return 0
}

// Cuts, counts, and reconciles a bounded window of `.Concatenated` CBOR records in one parallel pass per attempt,
// assigning exact `[lo, hi)`, `count`, `offset`, and `limit` per chunk. Returns `ok = true` only when at least two
// active chunks cover `>= build.PARALLEL_MIN_RECORDS` records and either fill `cap` or reach EOF.
@(private = "file", require_results)
concat_plan_window :: proc(r: ^tape.Records, cap: int, chunks: []tape.Record_Chunk, $S: Spec) -> (nc, active, total: int, ok: bool) {
	src := r.src
	n := u64(len(src))
	pos := r.pos
	if pos >= n || cap < build.PARALLEL_MIN_RECORDS || r.opts.runner == nil || r.opts.runner.threads <= 0 {
		return 0, 0, 0, false
	}
	hint := sample_concat_hint(src, pos, S)
	avg := hint.avg_bytes
	if r.index >= 16 && pos > 0 {
		avg = max(pos / r.index, 1)
	}
	rem := n - pos
	win_end := n
	if avg > 0 && u64(cap) <= rem / avg {
		est := u64(cap) * avg
		pad := est / 8 if r.index >= 64 else est / 3
		target := rem if est >= rem - pad else est + pad
		if target < rem - rem / 4 {
			win_end = pos + target
		}
	}

	Raw_Part :: struct {
		lo, hi: u64,
		count:  u64,
		ok:     bool,
	}
	parts: [tape.MAX_RECORD_CHUNKS]Raw_Part = ---
	Plan_Job :: struct {
		src:   []u8,
		pos:   u64,
		rem:   u64,
		want:  int,
		hint:  Concat_Hint,
		parts: []Raw_Part,
		claim: build.Worker_Cursor,
	}

	for attempt in 0 ..< 2 {
		win_rem := win_end - pos
		want := min(tape.record_chunk_count(r.opts.runner, int(win_rem), cap), len(chunks))
		if want < 2 {
			if win_end < n {
				win_end = n
				continue
			}
			return 0, 0, 0, false
		}
		pj := Plan_Job{src = src, pos = pos, rem = win_rem, want = want, hint = hint, parts = parts[:want]}
		workers := min(r.opts.runner.threads, want - 1) + 1
		build.fan_workers(r.opts.runner, workers, &pj, proc(j: ^Plan_Job, _: int) {
			n_all := u64(len(j.src))
			for {
				k, claimed := build.worker_cursor_next(&j.claim, j.want)
				if !claimed {
					return
				}
				cut := j.pos + j.rem * u64(k) / u64(j.want)
				stop := j.pos + j.rem * u64(k + 1) / u64(j.want) if k + 1 < j.want else j.pos + j.rem
				start := cut
				if k > 0 {
					start = guess_top_start(j.src, cut, stop, j.hint, S)
					if start == 0 {
						j.parts[k] = {}
						continue
					}
				}
				cur := start
				cnt := u64(0)
				good := true
				for cur < stop {
					next, sok := skip_one_item(j.src, cur, n_all, S)
					if !sok {
						good = false
						break
					}
					cur = next
					cnt += 1
				}
				j.parts[k] = {lo = start, hi = cur, count = cnt, ok = good}
			}
		})

		// Reconcile speculative chunk boundaries sequentially so every emitted chunk has exact `[lo, hi)` and `count`.
		nc = 0
		cur := pos
		for k in 0 ..< want {
			p := parts[k]
			if p.count == 0 {
				break
			}
			if cur < p.lo {
				gap_cnt := u64(0)
				gap_ok := true
				for cur < p.lo {
					next, sok := skip_one_item(src, cur, n, S)
					if !sok {
						gap_ok = false
						break
					}
					cur = next
					gap_cnt += 1
				}
				if !gap_ok || cur != p.lo {
					break
				}
				if nc > 0 {
					chunks[nc - 1].hi = cur
					chunks[nc - 1].end_pos = cur
					chunks[nc - 1].count += gap_cnt
				}
			}
			if cur != p.lo {
				break
			}
			chunks[nc] = {lo = p.lo, hi = p.hi, count = p.count, end_pos = p.hi}
			nc += 1
			cur = p.hi
			if !p.ok {
				break
			}
		}

		if nc < 2 {
			if win_end < n {
				win_end = n
				continue
			}
			return 0, 0, 0, false
		}
		non_empty: int
		active, total, non_empty = build.plan_chunk_slots(chunks[:nc], cap)
		last_hi := chunks[nc - 1].hi
		if total < cap && last_hi < n {
			if attempt == 0 && total > 0 && win_end < n {
				span := last_hi - pos
				est := rem if span > rem / u64(cap) * u64(total) else span * u64(cap) / u64(total)
				next_span := rem if est >= rem - est / 2 else est + est / 2
				cand := min(pos + next_span, n)
				win_end = n if cand <= win_end || cand >= n - rem / 4 else cand
				continue
			}
			// A fault or misguess stopped reconciliation before `cap` records and before EOF; let serial handle it.
			return 0, 0, 0, false
		}
		if non_empty < 2 || total < build.PARALLEL_MIN_RECORDS {
			if attempt == 0 && chunks[0].count >= u64(cap) && chunks[0].hi < win_end && chunks[0].hi - chunks[0].lo >= u64(max(tape.PARALLEL_RECORDS_FROM / 8, 2)) {
				win_end = chunks[0].hi
				continue
			}
			return 0, 0, 0, false
		}
		return nc, active, total, true
	}
	return 0, 0, 0, false
}

@(private)
concat_plan_window_for :: #force_inline proc "contextless" ($S: Spec) -> build.Plan_Window {
	return proc(r: ^tape.Records, cap: int, chunks: []tape.Record_Chunk, _: rawptr) -> (int, int, int, bool) {
		return concat_plan_window(r, cap, chunks, S)
	}
}
