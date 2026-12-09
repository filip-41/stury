// Streaming piece-by-piece read laws: feeding a text in windows cut at arbitrary offsets agrees with whole-text reads.
package testkit

import "base:runtime"
import "core:slice"
import "core:testing"
import "stury:lib/core/tape"

Piece_Run :: struct {
	src:   []u8,
	reads: ^tape.Reads,
	f:     ^tape.Format,
	opts:  tape.Options,
	cuts:  []int, // where each window but the last ends
}

// Allocator for ephemeral test-harness piece windows: uses `context.allocator` under sanitizers so every window gets
// its own heap redzone and UAF/OOB detection, and `context.temp_allocator` otherwise to avoid tracking-allocator lock
// contention across tens of thousands of cuts.
@(private)
window_allocator :: #force_inline proc() -> runtime.Allocator {
	when ODIN_SANITIZER_FLAGS != {} {
		return context.allocator
	}
	return context.temp_allocator
}

// Feeds `r.src` to `read` one window at a time, each from the last read's `keep` to the next cut, the last to the
// text's end, and gives the result of the read that ended. Each window is a copy of its bytes, overwritten with a byte
// no text holds once its read returns and another follows, so a read that keeps a pointer into a window it was given
// reads no byte of the text. For long multi-window runs outside sanitizers where `keep` stays fixed (as a build's does,
// borrowing from byte 0), the window buffer grows geometrically so only newly arrived bytes are copied between
// reallocations, while every growth moves to a fresh allocation and poisons the old one, and guard bytes past the
// window stay `0xFF`. The backing buffer of the last window, which a document may hold, is the caller's to free.
feed :: proc(r: Piece_Run, p: ^tape.Pieces, read: proc(window: []u8, r: Piece_Run, opts: tape.Options) -> bool, buf_allocator := context.allocator) -> (text: []u8) {
	opts := r.opts
	opts.pieces = p
	p.allocator = context.allocator
	grow := len(r.cuts) > 16 && ODIN_SANITIZER_FLAGS == {}
	buf: []u8
	buf_from, buf_valid: u64
	dropped: u64
	for i := 0; ; i += 1 {
		end := r.cuts[i] if i < len(r.cuts) else len(r.src)
		p.from, p.last = p.keep, i >= len(r.cuts)
		assert(p.keep >= dropped, "a read needs bytes its last read let go")
		dropped = p.keep
		need := end - int(p.keep)
		if !grow || buf == nil || p.keep != buf_from || need > len(buf) {
			cap := need
			if grow && !p.last && p.keep == buf_from && buf != nil {
				cap = min(max(need, 2 * len(buf)), len(r.src) - int(p.keep))
			}
			// The window before is freed once this one is made, so the two hold no byte in common.
			window := make([]u8, cap, buf_allocator)
			copy(window[:need], r.src[p.keep:end])
			if cap > need {
				slice.fill(window[need:min(cap, need + 64)], 0xFF)
			}
			if buf != nil {
				if grow {
					slice.fill(buf, 0xFF)
				}
				delete(buf, buf_allocator)
			}
			buf = window
			buf_from = p.keep
			buf_valid = u64(end)
		} else {
			if u64(end) > buf_valid {
				copy(buf[int(buf_valid - buf_from):need], r.src[buf_valid:end])
				buf_valid = u64(end)
			}
			if len(buf) > need {
				slice.fill(buf[need:min(len(buf), need + 64)], 0xFF)
			}
		}
		if !read(buf[:need], r, opts) || !p.more || p.last {
			// Return `buf` as-is (never clone+free it): `read` may have borrowed `buf[:need]` into a returned document.
			return buf
		}
		if !grow {
			slice.fill(buf, 0xFF)
		}
	}
}

// `pieces_agree_cuts` over `src` cut in two at every byte, in three at a sample of pairs, and in windows of every size
// up to a few dozen bytes, for a format whose records frame the text as one, and with `containers` as the children of a
// container too.
agree_in_pieces :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, paths: [][]tape.Step, name: string, containers := false) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	cuts_list := make([dynamic][]int, 0, len(src) + 1 + 12 + 40, context.temp_allocator)
	singles := make([]int, len(src) + 1, context.temp_allocator)
	for k in 0 ..= len(src) {
		singles[k] = k
		append(&cuts_list, singles[k:k + 1])
	}
	if len(src) >= 8 {
		pairs := make([][2]int, 12, context.temp_allocator)
		for k in 0 ..< 12 {
			i := (k * 7919) % len(src)
			j := i + 1 + (k * 104729) % (len(src) - i)
			pairs[k] = {i, j}
			append(&cuts_list, pairs[k][:])
		}
	}
	for size in 1 ..= 40 {
		append(&cuts_list, cuts_by(len(src), size))
	}
	return pieces_agree_cuts(t, reads, f, src, opts, cuts_list[:], paths, name, framing = .Concatenated, containers = containers)
}

// The reads of `src` in pieces cut at `cuts` give what the whole reads give: the verdict and fault, the document, the
// answer of each path and the scan of them, and the records of `src` framed as `framing`, with `containers` under
// `.Elements` and `.Members` too, as `records_pieces_agree_at` reads them.
pieces_agree :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, cuts: []int, paths: [][]tape.Step, name: string, limits: []int = nil, framing := tape.Framing.Lines, containers := false) -> bool {
	one := [1][]int{cuts}
	return pieces_agree_cuts(t, reads, f, src, opts, one[:], paths, name, limits, framing, containers)
}

// Returns the distinct cut schedules in `cuts_list`, preserving first-seen order.
@(private)
dedup_cuts :: proc(cuts_list: [][]int, allocator := context.temp_allocator) -> [][]int {
	if len(cuts_list) <= 1 {
		return cuts_list
	}
	out := make([dynamic][]int, 0, len(cuts_list), allocator)
	seen_empty := false
	seen_single := make(map[int]struct{}, 0, context.temp_allocator)
	seen_multi := make(map[u64][dynamic][]int, 0, context.temp_allocator)
	for cuts in cuts_list {
		switch len(cuts) {
		case 0:
			if seen_empty {
				continue
			}
			seen_empty = true
		case 1:
			if cuts[0] in seen_single {
				continue
			}
			seen_single[cuts[0]] = {}
		case:
			h := u64(14695981039346656037)
			for v in cuts {
				h = (h ~ u64(v)) * 1099511628211
			}
			h = (h ~ u64(len(cuts))) * 1099511628211
			dup := false
			if bucket, ok := seen_multi[h]; ok {
				for prev in bucket {
					if slice.equal(prev, cuts) {
						dup = true
						break
					}
				}
			}
			if dup {
				continue
			}
			bucket := seen_multi[h]
			if bucket.allocator.procedure == nil {
				bucket = make([dynamic][]int, 0, 2, context.temp_allocator)
			}
			append(&bucket, cuts)
			seen_multi[h] = bucket
		}
		append(&out, cuts)
	}
	return out[:]
}

// Checks `pieces_agree` across every cut schedule in `cuts_list`, computing the whole-text baseline reads and demand
// once for `src` instead of repeating them per cut.
pieces_agree_cuts :: proc(t: ^testing.T, reads: ^tape.Reads, f: ^tape.Format, src: []u8, opts: tape.Options, cuts_list: [][]int, paths: [][]tape.Step, name: string, limits: []int = nil, framing := tape.Framing.Lines, containers := false) -> bool {
	if len(cuts_list) == 0 {
		return true
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	unique_cuts := dedup_cuts(cuts_list)
	saved_user := context.user_ptr
	defer context.user_ptr = saved_user
	base := Piece_Run{src, reads, f, opts, nil}
	whole_err := reads.validate(f, src, opts, context.allocator)
	whole, berr := reads.build(f, src, opts, context.allocator)
	defer tape.destroy(&whole)
	Find_Want :: struct {
		a:   tape.Span_Answer,
		err: tape.Error,
	}
	find_wants := make([]Find_Want, len(paths) * 2)
	defer delete(find_wants)
	for path, pi in paths {
		for stop, si in ([2]bool{false, true}) {
			a, ferr := reads.find(f, src, path, {stop_early = stop}, opts, context.allocator)
			find_wants[pi * 2 + si] = {a, ferr}
		}
	}
	d, derr := tape.demand_of(paths, nil, limits, f.facts != {})
	defer tape.destroy(&d)
	scan_wants: [2]tape.Document
	scan_errs: [2]tape.Error
	defer for &w in scan_wants {
		tape.destroy(&w)
	}
	if derr == nil {
		for stop, si in ([2]bool{false, true}) {
			scan_wants[si], scan_errs[si] = reads.scan(f, src, &d, {stop_early = stop}, opts, context.allocator)
		}
	}
	win_alloc := window_allocator()
	for cuts in unique_cuts {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		r := base
		r.cuts = cuts
		{
			p: tape.Pieces
			defer tape.destroy(&p)
			got: tape.Error
			context.user_ptr = &got
			window := feed(r, &p, proc(window: []u8, r: Piece_Run, opts: tape.Options) -> bool {
				err := r.reads.validate(r.f, window, opts, context.allocator)
				(^tape.Error)(context.user_ptr)^ = err
				return err == nil
			}, win_alloc)
			defer delete(window, win_alloc)
			if !(got == whole_err && !p.more) {
				testing.expectf(t, false, "%s %v cut %v: validate %v, whole %v", name, f.name, cuts, got, whole_err)
				return false
			}
		}
		{
			p: tape.Pieces
			defer tape.destroy(&p)
			Got :: struct {
				doc: tape.Document,
				err: tape.Error,
			}
			got: Got
			defer tape.destroy(&got.doc)
			context.user_ptr = &got
			window := feed(r, &p, proc(window: []u8, r: Piece_Run, opts: tape.Options) -> bool {
				g := (^Got)(context.user_ptr)
				doc, err := r.reads.build(r.f, window, opts, context.allocator)
				tape.destroy(&g.doc)
				g.doc, g.err = doc, err
				return err == nil
			}, win_alloc)
			defer delete(window, win_alloc)
			if !(got.err == berr && same_documents(got.doc, whole)) {
				testing.expectf(t, false, "%s %v cut %v: build %v, whole %v", name, f.name, cuts, got.err, berr)
				return false
			}
		}
		{
			// Each document so far of a text that builds holds in its root's subtree the scalars of the whole document's,
			// up to the cut.
			p := tape.Pieces{so_far = true}
			defer tape.destroy(&p)
			Got :: struct {
				doc:   tape.Document,
				err:   tape.Error,
				whole: ^tape.Document,
				apart: bool,
			}
			got := Got{whole = &whole}
			defer tape.destroy(&got.doc)
			context.user_ptr = &got
			window := feed(r, &p, proc(window: []u8, r: Piece_Run, opts: tape.Options) -> bool {
				g := (^Got)(context.user_ptr)
				doc, err := r.reads.build(r.f, window, opts, context.allocator)
				tape.destroy(&g.doc)
				g.doc, g.err = doc, err
				if err == nil && opts.pieces.more && len(g.whole.nodes) > 0 && !scalars_lead(&doc, g.whole) {
					g.apart = true
				}
				return err == nil
			}, win_alloc)
			defer delete(window, win_alloc)
			if !(got.err == berr && !got.apart && same_documents(got.doc, whole)) {
				testing.expectf(t, false, "%s %v cut %v: build so far %v, whole %v, apart %v", name, f.name, cuts, got.err, berr, got.apart)
				return false
			}
		}
		for path, pi in paths {
			for stop, si in ([2]bool{false, true}) {
				read := tape.Read_Options{stop_early = stop}
				want := find_wants[pi * 2 + si]
				p: tape.Pieces
				Got :: struct {
					a:    tape.Span_Answer,
					err:  tape.Error,
					path: []tape.Step,
					read: tape.Read_Options,
				}
				got := Got{path = path, read = read}
				context.user_ptr = &got
				window := feed(r, &p, proc(window: []u8, r: Piece_Run, opts: tape.Options) -> bool {
					g := (^Got)(context.user_ptr)
					g.a, g.err = r.reads.find(r.f, window, g.path, g.read, opts, context.allocator)
					return g.err == nil
				}, win_alloc)
				defer delete(window, win_alloc)
				text := string(p.text)
				ok := got.err == want.err && (want.err != nil || got.a == want.a && (want.a.outcome != .Found || text == string(src[want.a.lo:want.a.hi])))
				tape.destroy(&p)
				if !ok {
					testing.expectf(t, false, "%s %v cut %v: find %v stop %v: %v %v, whole %v %v", name, f.name, cuts, path, stop, got.a, got.err, want.a, want.err)
					return false
				}
			}
		}
		if derr == nil {
			for stop, si in ([2]bool{false, true}) {
				read := tape.Read_Options{stop_early = stop}
				p: tape.Pieces
				Got :: struct {
					doc:  tape.Document,
					err:  tape.Error,
					d:    ^tape.Demand,
					read: tape.Read_Options,
				}
				got := Got{d = &d, read = read}
				context.user_ptr = &got
				window := feed(r, &p, proc(window: []u8, r: Piece_Run, opts: tape.Options) -> bool {
					g := (^Got)(context.user_ptr)
					doc, err := r.reads.scan(r.f, window, g.d, g.read, opts, context.allocator)
					tape.destroy(&g.doc)
					g.doc, g.err = doc, err
					return err == nil
				}, win_alloc)
				defer delete(window, win_alloc)
				ok := got.err == scan_errs[si] && same_documents(got.doc, scan_wants[si])
				tape.destroy(&got.doc)
				tape.destroy(&p)
				if !ok {
					testing.expectf(t, false, "%s %v cut %v: scan stop %v: %v, whole %v", name, f.name, cuts, stop, got.err, scan_errs[si])
					return false
				}
			}
		}
	}
	return records_pieces_agree_cuts_at(t, base, unique_cuts, framing, paths, &d if derr == nil else nil, name, containers)
}

// Whether the scalars of the root's subtree of `part`, a document so far, are the first scalars of `whole`'s root.
@(private = "file")
scalars_lead :: proc(part, whole: ^tape.Document) -> bool {
	if len(part.nodes) == 0 {
		return true
	}
	if len(whole.nodes) == 0 {
		return false
	}
	k := 0
	whole_end := int(whole.nodes[0].n) if whole.nodes[0].kind > .Plain else 1
	for n in part.nodes[:int(part.nodes[0].n) if part.nodes[0].kind > .Plain else 1] {
		if n.kind > .Plain {
			continue
		}
		for k < whole_end && whole.nodes[k].kind > .Plain {
			k += 1
		}
		if k >= whole_end || whole.nodes[k] != n {
			return false
		}
		k += 1
	}
	return true
}
