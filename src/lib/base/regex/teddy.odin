#+private
#+vet !unused-imports
package regex

// Teddy / Fat Teddy multi-literal SIMD prefilter for `Search_Kind.Teddy`.
// Extracts 2..64 mandatory head literal prefixes (each with length >= 3) and scans via 8-bucket (Slim Teddy) or
// 16-bucket (Fat Teddy) 3-byte nibble-fingerprint tables using 128-bit shuffles (SSSE3 `pshufb`, NEON `tbl`, Wasm
// `i8x16.swizzle`, or a clean scalar fallback under `NO_SIMD`).

import "base:intrinsics"
import "core:mem"
import "core:simd"
import "core:simd/x86"
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/kernel"

TEDDY_MIN_LEN :: 3
MAX_TEDDY_LITERALS :: 64
@(private = "file")
MAX_TEDDY_PREFIX :: 24

@(private = "file")
V :: #simd[16]u8

Teddy :: struct {
	lo0, hi0:  [2]V,
	lo1, hi1:  [2]V,
	lo2, hi2:  [2]V,
	literals:  []string, // sorted by bucket [0..15]
	bucket_lo: [16]u8,
	bucket_hi: [16]u8,
	min_len:   int,
	fat:       bool,
}

// O(1) precheck before stack/arena setup: when `literal_prefix` failed, an eligible Teddy pattern must reach an
// `.Alt` (or ASCII-folded `.Char`) at its first consuming node.
@(private = "file", require_results)
has_teddy_head :: proc "contextless" (n: ^Node) -> bool {
	cur := n
	for cur != nil {
		#partial switch cur.kind {
		case .Alt:
			return true
		case .Char:
			return cur.fold
		case .Group:
			cur = cur.kids[0]
		case .Look:
			if cur.look != .Atomic {
				return false
			}
			cur = cur.kids[0]
		case .Cat:
			next: ^Node
			for k in cur.kids {
				if k.kind == .Empty || (k.kind == .Assert && k.assert < .Fail) {
					continue
				}
				next = k
				break
			}
			cur = next
		case:
			return false
		}
	}
	return false
}

// Extracts 2..64 mandatory head literals of length >= `TEDDY_MIN_LEN` from `root` and builds a `Teddy` prefilter in
// `out_alloc`, using `tmp_alloc` for scratch. Returns nil if the pattern is ineligible or an allocation fails.
@(require_results)
build_teddy :: proc(root: ^Node, out_alloc, tmp_alloc: mem.Allocator) -> ^Teddy {
	if !has_teddy_head(root) {
		return nil
	}
	arena: Scratch_Arena
	initial: [1024]byte = ---
	scratch_arena_init(&arena, tmp_alloc, block_size = 2048, initial = initial[:])
	defer scratch_arena_destroy(&arena)

	lits := make([dynamic]string, 0, 8, scratch_arena_allocator(&arena))
	if _, ok := extract_head_literals(root, &lits, scratch_arena_allocator(&arena)); !ok {
		return nil
	}
	if len(lits) < 2 {
		return nil
	}
	// Sort, deduplicate, and prune strict prefixes so `"ERR"` subsumes `"ERROR"` and shrinks bucket load.
	for i in 1 ..< len(lits) {
		key := lits[i]
		j := i - 1
		for ; j >= 0 && lits[j] > key; j -= 1 {
			lits[j + 1] = lits[j]
		}
		lits[j + 1] = key
	}
	kept := make([dynamic]string, 0, len(lits), scratch_arena_allocator(&arena))
	for s in lits {
		if len(s) < TEDDY_MIN_LEN {
			return nil
		}
		shadowed := false
		for prev in kept {
			if strings.has_prefix(s, prev) {
				shadowed = true
				break
			}
		}
		if !shadowed {
			append(&kept, s)
		}
	}
	if len(kept) < 2 || len(kept) > MAX_TEDDY_LITERALS {
		return nil
	}
	min_len := max(int)
	for s in kept {
		min_len = min(min_len, len(s))
	}

	context.allocator = out_alloc
	t := new(Teddy)
	if t == nil {
		return nil
	}
	t.min_len = min_len
	t.fat = len(kept) > 8
	num_buckets := 16 if t.fat else 8

	// Group literals by bucket (`i % num_buckets`) so `t.literals[bucket_lo[b]:bucket_hi[b]]` is contiguous.
	t.literals = make([]string, len(kept))
	if len(t.literals) != len(kept) {
		return nil
	}
	counts: [16]u8
	for _, i in kept {
		counts[i % num_buckets] += 1
	}
	off := u8(0)
	for b in 0 ..< num_buckets {
		t.bucket_lo[b] = off
		t.bucket_hi[b] = off
		off += counts[b]
	}

	lo0, hi0, lo1, hi1, lo2, hi2: [2][16]u8
	for s, i in kept {
		b := i % num_buckets
		cloned, err := strings.clone(s, out_alloc)
		if err != nil || len(cloned) != len(s) {
			return nil
		}
		idx := int(t.bucket_hi[b])
		t.literals[idx] = cloned
		t.bucket_hi[b] = u8(idx + 1)

		bank := b >> 3
		bit := u8(1) << uint(b & 7)
		c0, c1, c2 := s[0], s[1], s[2]
		lo0[bank][c0 & 15] |= bit
		hi0[bank][c0 >> 4] |= bit
		lo1[bank][c1 & 15] |= bit
		hi1[bank][c1 >> 4] |= bit
		lo2[bank][c2 & 15] |= bit
		hi2[bank][c2 >> 4] |= bit
	}
	t.lo0 = {transmute(V)lo0[0], transmute(V)lo0[1]}
	t.hi0 = {transmute(V)hi0[0], transmute(V)hi0[1]}
	t.lo1 = {transmute(V)lo1[0], transmute(V)lo1[1]}
	t.hi1 = {transmute(V)hi1[0], transmute(V)hi1[1]}
	t.lo2 = {transmute(V)lo2[0], transmute(V)lo2[1]}
	t.hi2 = {transmute(V)hi2[0], transmute(V)hi2[1]}
	return t
}

// Extracts mandatory head literal prefixes from `n` into `out` (at most `MAX_TEDDY_LITERALS`).
// `whole_fixed` is true when every literal in `out` covers the full length of `n` so a following `.Cat` element can
// be appended at a fixed boundary. Returns `ok = false` if `n` can match empty or has no literal prefix.
@(private = "file", require_results)
extract_head_literals :: proc(n: ^Node, out: ^[dynamic]string, alloc: mem.Allocator) -> (whole_fixed, ok: bool) {
	#partial switch n.kind {
	case .Char, .Str:
		if literal(n) {
			buf: [4]byte
			text := literal_text(n, &buf)
			truncated := len(text) > MAX_TEDDY_PREFIX
			if truncated {
				text = text[:MAX_TEDDY_PREFIX]
			}
			cloned, err := strings.clone(text, alloc)
			if err != nil {
				return false, false
			}
			append(out, cloned)
			return !truncated, true
		}
		if n.kind == .Char && n.fold && utf8.valid_rune(n.r) && n.r < 0x80 && !folds_outside(n.r) {
			lo := byte(fold(n.r))
			hi := lo - 32 if lo >= 'a' && lo <= 'z' else lo
			s0, e0 := strings.clone(string([]byte{lo}), alloc)
			if e0 != nil { return false, false }
			append(out, s0)
			if hi != lo {
				s1, e1 := strings.clone(string([]byte{hi}), alloc)
				if e1 != nil { return false, false }
				append(out, s1)
			}
			return true, true
		}
		return false, false
	case .Group:
		return extract_head_literals(n.kids[0], out, alloc)
	case .Look:
		if n.look == .Atomic {
			return extract_head_literals(n.kids[0], out, alloc)
		}
		return false, false
	case .Alt:
		all_fixed := true
		for k in n.kids {
			sub := make([dynamic]string, 0, 4, alloc)
			sub_fixed, sub_ok := extract_head_literals(k, &sub, alloc)
			if !sub_ok || len(sub) == 0 {
				return false, false
			}
			if len(out^) + len(sub) > MAX_TEDDY_LITERALS {
				return false, false
			}
			all_fixed &&= sub_fixed
			append(out, ..sub[:])
		}
		return all_fixed, len(out^) > 0
	case .Cat:
		cur := make([dynamic]string, 0, 8, alloc)
		append(&cur, "")
		all_fixed := true
		i := 0
		for i < len(n.kids) {
			k := n.kids[i]
			if k.kind == .Empty || (k.kind == .Assert && k.assert < .Fail) {
				i += 1
				continue
			}
			if k.kind == .Keep {
				all_fixed = false
				break
			}
			all_long := len(cur) > 0 && cur[0] != ""
			if all_long {
				for s in cur {
					if len(s) < MAX_TEDDY_PREFIX {
						all_long = false
						break
					}
				}
			}
			if all_long {
				all_fixed = false
				break
			}
			sub := make([dynamic]string, 0, 4, alloc)
			sub_fixed, sub_ok := extract_head_literals(k, &sub, alloc)
			if !sub_ok || len(sub) == 0 {
				all_fixed = false
				break
			}
			if len(cur) * len(sub) > MAX_TEDDY_LITERALS {
				all_fixed = false
				break
			}
			if len(sub) > 1 && len(cur) * len(sub) > 8 {
				ready := true
				for s in cur {
					if len(s) < TEDDY_MIN_LEN {
						ready = false
						break
					}
				}
				if ready {
					all_fixed = false
					break
				}
			}
			next := make([dynamic]string, 0, len(cur) * len(sub), alloc)
			for p in cur {
				for q in sub {
					joined, err := strings.concatenate({p, q}, alloc)
					if err != nil {
						return false, false
					}
					if len(joined) > MAX_TEDDY_PREFIX {
						joined = joined[:MAX_TEDDY_PREFIX]
						sub_fixed = false
					}
					append(&next, joined)
				}
			}
			cur = next
			if !sub_fixed {
				all_fixed = false
				break
			}
			i += 1
		}
		for s in cur {
			if s == "" {
				return false, false
			}
		}
		if len(cur) > MAX_TEDDY_LITERALS {
			return false, false
		}
		append(out, ..cur[:])
		return all_fixed, len(out^) > 0
	case .Repeat:
		if n.min == 0 {
			return false, false
		}
		sub := make([dynamic]string, 0, 4, alloc)
		sub_fixed, sub_ok := extract_head_literals(n.kids[0], &sub, alloc)
		if !sub_ok || len(sub) == 0 {
			return false, false
		}
		fixed := n.min == n.max && sub_fixed
		if n.min == 1 {
			append(out, ..sub[:])
			return fixed, true
		}
		if len(sub) == 1 && sub_fixed {
			unit := sub[0]
			b := strings.builder_make(alloc)
			truncated := false
			for _ in 0 ..< n.min {
				if strings.builder_len(b) >= MAX_TEDDY_PREFIX {
					truncated = true
					break
				}
				strings.write_string(&b, unit)
			}
			s := strings.to_string(b)
			if len(s) > MAX_TEDDY_PREFIX {
				s = s[:MAX_TEDDY_PREFIX]
				truncated = true
			}
			append(out, s)
			return fixed && !truncated, true
		}
		// Multiple branches repeated >= 2 times: the first iteration's branches are still mandatory prefixes.
		append(out, ..sub[:])
		return false, true
	}
	return false, false
}

// Returns the byte index of the first occurrence of any literal in `t` within `haystack`, or -1.
@(require_results)
skip_teddy :: #force_no_inline proc "contextless" (t: ^Teddy, haystack: string) -> int {
	if len(haystack) < t.min_len {
		return -1
	}
	when kernel.NO_SIMD {
		return teddy_scan_scalar(t, haystack, 0)
	} else {
		if t.fat {
			return teddy_scan_simd(t, haystack, true)
		}
		return teddy_scan_simd(t, haystack, false)
	}
}

// Budgeted variant of `skip_teddy` for caller-limited searches (`steps > 0`).
@(cold, require_results)
skip_teddy_budget :: #force_no_inline proc "contextless" (t: ^Teddy, haystack: string, budget: ^Step_Budget) -> int {
	if budget == nil {
		return skip_teddy(t, haystack)
	}
	if len(haystack) < t.min_len {
		return -1
	}
	max_work, work_ok := budget_max_work(budget)
	if !work_ok {
		return -1
	}
	scan_end := len(haystack)
	if max_work < u64(len(haystack) - t.min_len + 1) {
		scan_end = min(len(haystack), int(max_work) + t.min_len - 1)
	}
	k := skip_teddy(t, haystack[:scan_end])
	if k >= 0 {
		charge_skip_bytes(budget, u64(k + t.min_len))
		return -1 if budget.exceeded else k
	}
	scanned := max(scan_end - t.min_len + 1, 0)
	charge_skip_bytes(budget, u64(scanned))
	return -1
}

// Dispatch helper for `skip_to_lead`, kept out-of-line so Teddy does not bloat DFA hot loops.
@(require_results)
skip_teddy_lead :: #force_no_inline proc "contextless" (
	h: ^Search_Opt,
	s: string,
	i: int,
	anchored: bool,
	$BUDGET: bool,
	budget: ^Step_Budget,
) -> int {
	if anchored {
		return i if teddy_match_at(h.teddy, s, i) else -1
	}
	k := skip_teddy_budget(h.teddy, s[i:], budget) when BUDGET else skip_teddy(h.teddy, s[i:])
	return i + k if k >= 0 else -1
}

// Whether any literal in `t` matches `s` starting exactly at `pos`.
@(require_results)
teddy_match_at :: #force_no_inline proc "contextless" (t: ^Teddy, s: string, pos: int) -> bool {
	if len(s) - pos < t.min_len {
		return false
	}
	#no_bounds_check c0, c1, c2 := s[pos], s[pos + 1], s[pos + 2]
	bmask := teddy_scalar_mask(t, c0, c1, c2)
	return bmask != 0 && teddy_verify_at(t, s, pos, bmask)
}

@(private = "file", require_results)
teddy_bank_scalar :: #force_inline proc "contextless" (t: ^Teddy, bank: int, c0, c1, c2: u8) -> u8 #no_bounds_check {
	lo0, hi0 := transmute([16]u8)t.lo0[bank], transmute([16]u8)t.hi0[bank]
	lo1, hi1 := transmute([16]u8)t.lo1[bank], transmute([16]u8)t.hi1[bank]
	lo2, hi2 := transmute([16]u8)t.lo2[bank], transmute([16]u8)t.hi2[bank]
	return (lo0[c0 & 15] & hi0[c0 >> 4]) & (lo1[c1 & 15] & hi1[c1 >> 4]) & (lo2[c2 & 15] & hi2[c2 >> 4])
}

@(private = "file", require_results)
teddy_scalar_mask :: #force_inline proc "contextless" (t: ^Teddy, c0, c1, c2: u8) -> u16 {
	ma := teddy_bank_scalar(t, 0, c0, c1, c2)
	if !t.fat {
		return u16(ma)
	}
	return u16(ma) | (u16(teddy_bank_scalar(t, 1, c0, c1, c2)) << 8)
}

@(private = "file", require_results)
teddy_scan_scalar :: proc "contextless" (t: ^Teddy, s: string, start: int) -> int {
	limit := len(s) - t.min_len
	for pos := start; pos <= limit; pos += 1 {
		#no_bounds_check c0, c1, c2 := s[pos], s[pos + 1], s[pos + 2]
		if bmask := teddy_scalar_mask(t, c0, c1, c2); bmask != 0 && teddy_verify_at(t, s, pos, bmask) {
			return pos
		}
	}
	return -1
}

when !kernel.NO_SIMD {
	@(private = "file")
	TEDDY_FEATURES :: "ssse3,sse4.1,sse4.2,popcnt" when ODIN_ARCH == .amd64 else ""

	@(private = "file", require_results, enable_target_feature = TEDDY_FEATURES)
	swizzle16 :: #force_inline proc "contextless" (t, idx: V) -> V {
		when ODIN_ARCH == .amd64 {
			return transmute(V)x86._mm_shuffle_epi8(transmute(x86.__m128i)t, transmute(x86.__m128i)idx)
		} else {
			return simd.runtime_swizzle(t, idx)
		}
	}

	@(private = "file", require_results, enable_target_feature = TEDDY_FEATURES)
	teddy_bank_simd :: #force_inline proc "contextless" (lo0, hi0, lo1, hi1, lo2, hi2, l0, h0, l1, h1, l2, h2: V) -> V {
		return simd.bit_and(
			simd.bit_and(
				simd.bit_and(swizzle16(lo0, l0), swizzle16(hi0, h0)),
				simd.bit_and(swizzle16(lo1, l1), swizzle16(hi1, h1)),
			),
			simd.bit_and(swizzle16(lo2, l2), swizzle16(hi2, h2)),
		)
	}

	@(private = "file", require_results, enable_target_feature = TEDDY_FEATURES)
	teddy_scan_simd :: #force_no_inline proc "contextless" (t: ^Teddy, s: string, $FAT: bool) -> int #no_bounds_check {
		p := raw_data(s)
		n := len(s)
		i := 0
		lo0a, hi0a, lo1a, hi1a, lo2a, hi2a := t.lo0[0], t.hi0[0], t.lo1[0], t.hi1[0], t.lo2[0], t.hi2[0]
		when FAT {
			lo0b, hi0b, lo1b, hi1b, lo2b, hi2b := t.lo0[1], t.hi0[1], t.lo1[1], t.hi1[1], t.lo2[1], t.hi2[1]
		}
		low_mask := V(0x0F)
		four := V(4)
		for ; i + 18 <= n; i += 16 {
			v0 := kernel.load16(p[i:])
			v1 := kernel.load16(p[i + 1:])
			v2 := kernel.load16(p[i + 2:])
			l0, h0 := simd.bit_and(v0, low_mask), simd.shr(v0, four)
			l1, h1 := simd.bit_and(v1, low_mask), simd.shr(v1, four)
			l2, h2 := simd.bit_and(v2, low_mask), simd.shr(v2, four)
			ca := teddy_bank_simd(lo0a, hi0a, lo1a, hi1a, lo2a, hi2a, l0, h0, l1, h1, l2, h2)
			when FAT {
				cb := teddy_bank_simd(lo0b, hi0b, lo1b, hi1b, lo2b, hi2b, l0, h0, l1, h1, l2, h2)
				cand := simd.bit_or(ca, cb)
			} else {
				cand := ca
			}
			if !kernel.all_zero(cand) {
				nz := simd.lanes_ne(cand, V(0))
				ca_bytes := transmute([16]u8)ca
				when FAT {
					cb_bytes := transmute([16]u8)cb
				}
				when ODIN_ARCH == .arm64 {
					bits := transmute(u64)cast(#simd[8]u8)simd.shr(transmute(#simd[8]u16)nz, 4)
				} else {
					bits := u64(transmute(u16)simd.extract_msbs(nz))
				}
				for bits != 0 {
					j: int
					when ODIN_ARCH == .arm64 {
						j = int(intrinsics.count_trailing_zeros(bits) >> 2)
						bits &~= u64(0xF) << uint(j << 2)
					} else {
						j = int(intrinsics.count_trailing_zeros(bits))
						bits &= bits - 1
					}
					bmask := u16(ca_bytes[j])
					when FAT {
						bmask |= u16(cb_bytes[j]) << 8
					}
					if teddy_verify_at(t, s, i + j, bmask) {
						return i + j
					}
				}
			}
		}
		return teddy_scan_scalar(t, s, i)
	}
}

@(private = "file", require_results)
teddy_verify_at :: #force_inline proc "contextless" (t: ^Teddy, s: string, pos: int, bmask: u16) -> bool {
	rem := len(s) - pos
	for m := bmask; m != 0; m &= m - 1 {
		b := intrinsics.count_trailing_zeros(m)
		#no_bounds_check lo := int(t.bucket_lo[b])
		#no_bounds_check hi := int(t.bucket_hi[b])
		for k in lo ..< hi {
			#no_bounds_check lit := t.literals[k]
			if rem >= len(lit) && s[pos:pos + len(lit)] == lit {
				return true
			}
		}
	}
	return false
}
