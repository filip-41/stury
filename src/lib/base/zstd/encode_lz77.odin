#+private
package zstd

import "base:intrinsics"
import "base:runtime"

// LZ77 match finder, hash/chain tables, sliding window, and repeat-offset tracking for `encode.odin`.

@(private = "file")
ENC_HASH_LOG :: 15
@(private = "file")
ENC_HASH_SIZE :: 1 << ENC_HASH_LOG
@(private = "file")
ENC_CHAIN_LOG :: 17
@(private = "file")
ENC_CHAIN_SIZE :: 1 << ENC_CHAIN_LOG
@(private = "file")
ENC_CHAIN_MASK :: ENC_CHAIN_SIZE - 1

Seq :: struct {
	ll:     u32,
	ml:     u32,
	of_val: u32,
}

Encoder_State :: struct {
	// Kept at offset 0 for zero-offset indexed loads in the LZ77 hot loop.
	// Stores `pos + 1` (`0` = empty) so zero-initialized state needs no `-1` fill and `slide_window` rebases via saturating sub.
	hash:           [ENC_HASH_SIZE]u32,
	chain:          []u16, // allocated lazily for levels >= 4
	rep:            [3]u32,
	prev_huf:       Huf_Enc_Table,
	literals:       [dynamic]u8,
	seqs:           [dynamic]Seq,
	block_buf:      [dynamic]u8,
	huf_buf:        [dynamic]u8,
	scratch:        [dynamic]u8,
	win_buf:        [dynamic]u8,
	hist_len:       int,
	window_size:    int,
	level:          int,
	single_segment: bool,
	allocator:      runtime.Allocator,
}

@(private = "file")
hash4_u32 :: #force_inline proc "contextless" (v: u32) -> u32 {
	return (v * 2654435761) >> (32 - ENC_HASH_LOG)
}

@(require_results)
encoder_state_init :: proc(opts: Compress_Options, single_segment: bool, allocator: runtime.Allocator) -> (es: ^Encoder_State, err: Error) {
	s, aerr := new(Encoder_State, allocator)
	if aerr != nil || s == nil {
		return nil, .Out_Of_Memory
	}
	s.allocator = allocator
	s.literals.allocator = allocator
	s.seqs.allocator = allocator
	s.block_buf.allocator = allocator
	s.huf_buf.allocator = allocator
	s.scratch.allocator = allocator
	s.win_buf.allocator = allocator

	lvl := opts.level if opts.level != 0 else 3
	s.level = clamp(lvl, 1, 9)
	wlog := effective_window_log(opts.window_log)
	s.window_size = 1 << wlog
	s.single_segment = single_segment

	if s.level >= 4 {
		chain, cerr := make([]u16, ENC_CHAIN_SIZE, allocator)
		if cerr != nil || len(chain) != ENC_CHAIN_SIZE {
			encoder_state_destroy(s)
			return nil, .Out_Of_Memory
		}
		s.chain = chain
	}

	if opts.dict != nil && opts.dict.has_tables {
		s.rep = opts.dict.rep
	} else {
		s.rep = {1, 4, 8}
	}

	// Preload dictionary content into window history and seed hash table.
	if opts.dict != nil && len(opts.dict.content) > 0 {
		dict_content := opts.dict.content
		take := len(dict_content)
		if !single_segment && take > s.window_size {
			take = s.window_size
		}
		// Keep dictionary prefix bounded so single-segment hash indexing stays fast and memory-bounded.
		if single_segment && take > max(s.window_size, 256 * 1024) {
			take = max(s.window_size, 256 * 1024)
		}
		if take > 0 {
			if !append_bytes(&s.win_buf, dict_content[len(dict_content) - take:]) {
				encoder_state_destroy(s)
				return nil, .Out_Of_Memory
			}
			s.hist_len = take
			index_range(s, 0, take)
		}
	}

	return s, .None
}

encoder_state_destroy :: proc(es: ^Encoder_State) {
	if es == nil {
		return
	}
	alloc := es.allocator
	if len(es.chain) > 0 {
		delete(es.chain, alloc)
	}
	delete(es.literals)
	delete(es.seqs)
	delete(es.block_buf)
	delete(es.huf_buf)
	delete(es.scratch)
	delete(es.win_buf)
	free(es, alloc)
}

// Precondition: `pos + 4 <= len(es.win_buf)` and `len(es.win_buf) < max(i32)`.
@(private = "file")
index_pos :: #force_inline proc "contextless" (es: ^Encoder_State, base: [^]u8, pos: int) #no_bounds_check {
	v := u32(intrinsics.unaligned_load((^u32le)(base[pos:])))
	h := hash4_u32(v)
	prev := int(es.hash[h]) - 1
	es.hash[h] = u32(pos + 1)
	if len(es.chain) > 0 {
		delta := pos - prev
		es.chain[pos & ENC_CHAIN_MASK] = u16(delta) if (prev >= 0 && delta > 0 && delta <= 65535) else 0
	}
}

// Precondition: `0 <= start <= end <= len(es.win_buf)`.
index_range :: proc "contextless" (es: ^Encoder_State, start, end: int) #no_bounds_check {
	if end - start < 4 {
		return
	}
	base := raw_data(es.win_buf)
	limit := end - 3
	for p := start; p < limit; p += 1 {
		index_pos(es, base, p)
	}
}

// Precondition: `0 <= a < b <= end <= len(es.win_buf)`.
@(private = "file")
match_len_at :: #force_inline proc "contextless" (base: [^]u8, a, b, end: int) -> int #no_bounds_check {
	k := 0
	rem := end - b
	for k + 8 <= rem {
		va := intrinsics.unaligned_load((^u64le)(base[a + k:]))
		vb := intrinsics.unaligned_load((^u64le)(base[b + k:]))
		diff := u64(va ~ vb)
		if diff != 0 {
			return k + int(intrinsics.count_trailing_zeros(diff) >> 3)
		}
		k += 8
	}
	for k < rem && base[a + k] == base[b + k] {
		k += 1
	}
	return k
}

// Walks the hash chain from `start_cand` up to `max_probes` steps for levels 4..9.
// Precondition: `0 <= min_pos <= start_cand < pos`, `pos + 4 <= block_end <= len(es.win_buf)`, `len(es.chain) == ENC_CHAIN_SIZE`.
@(private = "file")
find_best_match_chain :: proc "contextless" (
	es: ^Encoder_State,
	base: [^]u8,
	pos: int,
	start_cand: int,
	target4: u32le,
	block_end: int,
	min_pos: int,
	max_probes: int,
) -> (best_len: int, best_off: int) #no_bounds_check {
	cand := start_cand
	probes := 0
	for cand >= min_pos && cand < pos && probes < max_probes {
		if intrinsics.unaligned_load((^u32le)(base[cand:])) == target4 {
			if best_len < 4 || base[cand + best_len - 1] == base[pos + best_len - 1] {
				ml := 4 + match_len_at(base, cand + 4, pos + 4, block_end)
				if ml > best_len {
					best_len = ml
					best_off = pos - cand
					if pos + best_len >= block_end || best_len >= 128 {
						break
					}
				}
			}
		}
		delta := int(es.chain[cand & ENC_CHAIN_MASK])
		if delta == 0 {
			break
		}
		cand -= delta
		probes += 1
	}
	return best_len, best_off
}

// Encodes repeat-offset value (1..3 for repeat, else off + 3) and updates `rep` per RFC 8878 §3.1.1.5.
@(private = "file", require_results)
encode_offset_and_update_rep :: proc "contextless" (rep: ^[3]u32, ll: u32, off: u32) -> u32 #no_bounds_check {
	if ll > 0 {
		if off == rep[0] {
			return 1
		}
		if off == rep[1] {
			rep[1] = rep[0]
			rep[0] = off
			return 2
		}
		if off == rep[2] {
			rep[2] = rep[1]
			rep[1] = rep[0]
			rep[0] = off
			return 3
		}
	} else {
		if off == rep[1] {
			rep[1] = rep[0]
			rep[0] = off
			return 1
		}
		if off == rep[2] {
			rep[2] = rep[1]
			rep[1] = rep[0]
			rep[0] = off
			return 2
		}
		if rep[0] > 1 && off == rep[0] - 1 {
			rep[2] = rep[1]
			rep[1] = rep[0]
			rep[0] = off
			return 3
		}
	}
	rep[2] = rep[1]
	rep[1] = rep[0]
	rep[0] = off
	return off + 3
}

// Parses `es.win_buf[block_start : block_start + block_len]` into `es.literals` and `es.seqs`.
// Precondition: `0 <= block_start` and `block_start + block_len <= len(es.win_buf)`.
lz77_parse_block :: proc(es: ^Encoder_State, block_start, block_len: int) -> bool #no_bounds_check {
	clear(&es.literals)
	clear(&es.seqs)
	if block_len == 0 {
		return true
	}

	base := raw_data(es.win_buf)
	block_end := block_start + block_len
	anchor := block_start
	pos := block_start

	max_probes: int
	use_lazy: bool
	switch es.level {
	case 1, 2, 3: max_probes = 1;  use_lazy = false
	case 4:       max_probes = 4;  use_lazy = false
	case 5:       max_probes = 8;  use_lazy = true
	case 6:       max_probes = 16; use_lazy = true
	case 7:       max_probes = 32; use_lazy = true
	case 8:       max_probes = 48; use_lazy = true
	case:         max_probes = 64; use_lazy = true
	}

	step_shift := uint(7) if es.level == 1 else (uint(6) if es.level == 2 else uint(0))

	for pos + 4 <= block_end {
		max_dist := pos if es.single_segment else min(pos, es.window_size)
		cur4 := intrinsics.unaligned_load((^u32le)(base[pos:]))

		// Quick repeat-offset check at `rep[0]` (or `rep[1]` when `ll == 0`).
		ml, off := 0, 0
		cur_ll := pos - anchor
		rep_cand := int(es.rep[0]) if cur_ll > 0 else int(es.rep[1])
		if rep_cand > 0 && rep_cand <= max_dist && intrinsics.unaligned_load((^u32le)(base[pos - rep_cand:])) == cur4 {
			ml = 4 + match_len_at(base, pos - rep_cand + 4, pos + 4, block_end)
			off = rep_cand
		}

		h := hash4_u32(u32(cur4))
		cand := int(es.hash[h]) - 1
		if ml < 32 {
			min_pos := pos - max_dist
			if cand >= min_pos && cand < pos {
				hml, hoff := 0, 0
				if es.level < 4 {
					if intrinsics.unaligned_load((^u32le)(base[cand:])) == cur4 {
						hml = 4 + match_len_at(base, cand + 4, pos + 4, block_end)
						hoff = pos - cand
					}
				} else {
					hml, hoff = find_best_match_chain(es, base, pos, cand, cur4, block_end, min_pos, max_probes)
				}
				if hml >= 4 && (hml > ml + 1 || ml == 0) {
					ml = hml
					off = hoff
				}
			}
		}

		// Update hash and chain directly, reusing `h` and `cand`.
		es.hash[h] = u32(pos + 1)
		if len(es.chain) > 0 {
			delta := pos - cand
			es.chain[pos & ENC_CHAIN_MASK] = u16(delta) if (cand >= 0 && delta > 0 && delta <= 65535) else 0
		}

		if ml < 4 {
			if step_shift > 0 {
				skip := 1 + ((pos - anchor) >> step_shift)
				pos += skip
			} else {
				pos += 1
			}
			continue
		}

		// Lazy matching (levels 5..9): check if `pos + 1` yields a meaningfully longer match.
		if use_lazy && pos + 5 <= block_end && ml < 64 {
			next_pos := pos + 1
			next_max := next_pos if es.single_segment else min(next_pos, es.window_size)
			next_min := next_pos - next_max
			next4 := intrinsics.unaligned_load((^u32le)(base[next_pos:]))
			nh := hash4_u32(u32(next4))
			ncand := int(es.hash[nh]) - 1
			if ncand >= next_min && ncand < next_pos {
				nml, noff := find_best_match_chain(es, base, next_pos, ncand, next4, block_end, next_min, max_probes / 2)
				if nml >= ml + 2 {
					pos = next_pos
					es.hash[nh] = u32(pos + 1)
					ndelta := pos - ncand
					es.chain[pos & ENC_CHAIN_MASK] = u16(ndelta) if ndelta <= 65535 else 0
					ml = nml
					off = noff
				}
			}
		}

		// Emit literal run `[anchor ..< pos]` + match `(ml, off)`.
		ll := pos - anchor
		if ll > 0 {
			if !append_bytes(&es.literals, es.win_buf[anchor:pos]) {
				return false
			}
		}
		of_val := encode_offset_and_update_rep(&es.rep, u32(ll), u32(off))
		old_seqs := len(es.seqs)
		if _, aerr := append(&es.seqs, Seq{ll = u32(ll), ml = u32(ml), of_val = of_val}); aerr != nil || len(es.seqs) != old_seqs + 1 {
			return false
		}

		// Index positions inside the matched region (capped at higher levels for speed).
		match_end := pos + ml
		idx_limit := min(match_end, block_end - 3)
		if es.level <= 3 {
			if pos + 1 < idx_limit {
				index_pos(es, base, pos + 1)
			}
			if match_end - 2 > pos + 1 && match_end - 2 < idx_limit {
				index_pos(es, base, match_end - 2)
			}
		} else {
			max_idx := pos + min(ml, 64 if es.level <= 6 else 256)
			if max_idx > idx_limit {
				max_idx = idx_limit
			}
			for ip := pos + 1; ip < max_idx; ip += 1 {
				index_pos(es, base, ip)
			}
		}

		pos = match_end
		anchor = pos
	}

	if anchor < block_end {
		if !append_bytes(&es.literals, es.win_buf[anchor:block_end]) {
			return false
		}
	}
	return true
}

// Slides `es.win_buf` down to `min(hist_len + block_len, window_size)` and rebases hash entries via saturating subtraction.
// Precondition: `es.hist_len + block_len == len(es.win_buf)`.
slide_window :: proc(es: ^Encoder_State, block_len: int) #no_bounds_check {
	total := es.hist_len + block_len
	keep := min(total, es.window_size)
	shift := total - keep
	if shift > 0 {
		if keep > 0 {
			intrinsics.mem_copy(raw_data(es.win_buf), raw_data(es.win_buf)[shift:], keep)
		}
		resize(&es.win_buf, keep)
		s32 := u32(shift)
		for i in 0 ..< ENC_HASH_SIZE {
			v := es.hash[i]
			es.hash[i] = v - s32 if v > s32 else 0
		}
		if len(es.chain) > 0 && (shift & ENC_CHAIN_MASK) != 0 {
			intrinsics.mem_zero(raw_data(es.chain), len(es.chain) * size_of(u16))
		}
	}
	es.hist_len = keep
}
