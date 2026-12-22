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
import "core:strings"
import "core:unicode/utf8"
import "stury:lib/base/kernel"
import base_sort "stury:lib/base/sort"

@(private = "file")
TEDDY_MIN_LEN :: 3
@(private = "file")
MAX_TEDDY_LITERALS :: 64
@(private = "file")
MAX_TEDDY_PREFIX :: 24

@(private = "file")
V :: #simd[16]u8

@(private = "file")
Teddy_Bank :: struct {
	lo0, hi0: V,
	lo1, hi1: V,
	lo2, hi2: V,
}

Teddy :: struct {
	banks:     [2]Teddy_Bank, // 96 B contiguous per bank so Slim Teddy touches 1.5 cache lines instead of 3
	literals:  []string, // sorted by bucket [0..15]
	bucket_lo: [16]u8,
	bucket_hi: [16]u8,
	min_len:   int,
	fat:       bool,
}

@(private = "file", rodata)
ASCII_BYTES := [128]byte{
	0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
	16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31,
	32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47,
	48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63,
	64, 65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 75, 76, 77, 78, 79,
	80, 81, 82, 83, 84, 85, 86, 87, 88, 89, 90, 91, 92, 93, 94, 95,
	96, 97, 98, 99, 100, 101, 102, 103, 104, 105, 106, 107, 108, 109, 110, 111,
	112, 113, 114, 115, 116, 117, 118, 119, 120, 121, 122, 123, 124, 125, 126, 127,
}

// Extracts 2..64 mandatory head literals of length >= `TEDDY_MIN_LEN` from `root` and builds a `Teddy` prefilter in
// `out_alloc`, using `tmp_alloc` for scratch. Returns nil if the pattern is ineligible or an allocation fails.
@(require_results)
build_teddy :: proc(root: ^Node, out_alloc, tmp_alloc: mem.Allocator) -> ^Teddy {
	arena: Scratch_Arena
	initial: [1024]byte = ---
	scratch_arena_init(&arena, tmp_alloc, block_size = 2048, initial = initial[:])
	defer scratch_arena_destroy(&arena)

	arena_alloc := scratch_arena_allocator(&arena)
	lits, lerr := make([dynamic]string, 0, 8, arena_alloc)
	if lerr != nil || gate_failed(tmp_alloc) {
		return nil
	}
	if _, ok := extract_head_literals(root, &lits, arena_alloc); !ok || gate_failed(tmp_alloc) {
		return nil
	}
	if len(lits) < 2 {
		return nil
	}
	// Sort, deduplicate, and prune strict prefixes so `"ERR"` subsumes `"ERROR"` and shrinks bucket load.
	base_sort.ordered(lits[:])
	kept, kerr := make([dynamic]string, 0, len(lits), arena_alloc)
	if kerr != nil || gate_failed(tmp_alloc) {
		return nil
	}
	for s in lits {
		if len(s) < TEDDY_MIN_LEN {
			return nil
		}
		if len(kept) == 0 || !strings.has_prefix(s, kept[len(kept) - 1]) {
			if _, aerr := append(&kept, s); aerr != nil || gate_failed(tmp_alloc) {
				return nil
			}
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
	ok := false
	defer if !ok {
		for s in t.literals {
			if s != "" {
				delete(s, out_alloc)
			}
		}
		delete(t.literals, out_alloc)
		free(t, out_alloc)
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

	raw_banks: [2]struct {
		lo0, hi0, lo1, hi1, lo2, hi2: [16]u8,
	}
	for s, i in kept {
		b := i % num_buckets
		cloned, err := strings.clone(s, out_alloc)
		if err != nil {
			return nil
		}
		idx := int(t.bucket_hi[b])
		t.literals[idx] = cloned
		t.bucket_hi[b] = u8(idx + 1)

		bank := b >> 3
		bit := u8(1) << uint(b & 7)
		c0, c1, c2 := s[0], s[1], s[2]
		rb := &raw_banks[bank]
		rb.lo0[c0 & 15] |= bit
		rb.hi0[c0 >> 4] |= bit
		rb.lo1[c1 & 15] |= bit
		rb.hi1[c1 >> 4] |= bit
		rb.lo2[c2 & 15] |= bit
		rb.hi2[c2 >> 4] |= bit
	}
	for bank in 0 ..< 2 {
		rb := raw_banks[bank]
		t.banks[bank] = {
			lo0 = transmute(V)rb.lo0,
			hi0 = transmute(V)rb.hi0,
			lo1 = transmute(V)rb.lo1,
			hi1 = transmute(V)rb.hi1,
			lo2 = transmute(V)rb.lo2,
			hi2 = transmute(V)rb.hi2,
		}
	}
	ok = true
	return t
}

@(private = "file", require_results)
all_at_least :: proc "contextless" (cur: []string, n: int) -> bool {
	for s in cur {
		if len(s) < n {
			return false
		}
	}
	return true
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
			if _, aerr := append(out, cloned); aerr != nil {
				return false, false
			}
			return !truncated, true
		}
		if n.kind == .Char && n.fold && utf8.valid_rune(n.r) && n.r < 0x80 && !folds_outside(n.r) {
			lo := byte(fold(n.r))
			hi := lo - 32 if lo >= 'a' && lo <= 'z' else lo
			if _, aerr := append(out, string(ASCII_BYTES[lo:lo + 1])); aerr != nil {
				return false, false
			}
			if hi != lo {
				if _, aerr := append(out, string(ASCII_BYTES[hi:hi + 1])); aerr != nil {
					return false, false
				}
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
			sub, serr := make([dynamic]string, 0, 4, alloc)
			if serr != nil {
				return false, false
			}
			sub_fixed, sub_ok := extract_head_literals(k, &sub, alloc)
			if !sub_ok || len(sub) == 0 {
				return false, false
			}
			if len(out^) + len(sub) > MAX_TEDDY_LITERALS {
				return false, false
			}
			all_fixed &&= sub_fixed
			if _, aerr := append(out, ..sub[:]); aerr != nil {
				return false, false
			}
		}
		return all_fixed, len(out^) > 0
	case .Cat:
		cur, cerr := make([dynamic]string, 0, 8, alloc)
		if cerr != nil {
			return false, false
		}
		if _, aerr := append(&cur, ""); aerr != nil {
			return false, false
		}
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
			if len(cur) > 0 && cur[0] != "" && all_at_least(cur[:], MAX_TEDDY_PREFIX) {
				all_fixed = false
				break
			}
			sub, serr := make([dynamic]string, 0, 4, alloc)
			if serr != nil {
				return false, false
			}
			sub_fixed, sub_ok := extract_head_literals(k, &sub, alloc)
			if !sub_ok || len(sub) == 0 {
				all_fixed = false
				break
			}
			if len(cur) * len(sub) > MAX_TEDDY_LITERALS {
				all_fixed = false
				break
			}
			if len(sub) > 1 && len(cur) * len(sub) > 8 && all_at_least(cur[:], TEDDY_MIN_LEN) {
				all_fixed = false
				break
			}
			next, nerr := make([dynamic]string, 0, len(cur) * len(sub), alloc)
			if nerr != nil {
				return false, false
			}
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
					if _, aerr := append(&next, joined); aerr != nil {
						return false, false
					}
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
		if _, aerr := append(out, ..cur[:]); aerr != nil {
			return false, false
		}
		return all_fixed, len(out^) > 0
	case .Repeat:
		if n.min == 0 {
			return false, false
		}
		sub, serr := make([dynamic]string, 0, 4, alloc)
		if serr != nil {
			return false, false
		}
		sub_fixed, sub_ok := extract_head_literals(n.kids[0], &sub, alloc)
		if !sub_ok || len(sub) == 0 {
			return false, false
		}
		fixed := n.min == n.max && sub_fixed
		if n.min == 1 {
			if _, aerr := append(out, ..sub[:]); aerr != nil {
				return false, false
			}
			return fixed, true
		}
		if len(sub) == 1 && sub_fixed {
			unit := sub[0]
			copies := min(n.min, (MAX_TEDDY_PREFIX + len(unit) - 1) / len(unit))
			buf, berr := make([]byte, copies * len(unit), alloc)
			if berr != nil {
				return false, false
			}
			for j in 0 ..< copies {
				copy(buf[j * len(unit):], unit)
			}
			truncated := copies < n.min || len(buf) > MAX_TEDDY_PREFIX
			if _, aerr := append(out, string(buf[:min(len(buf), MAX_TEDDY_PREFIX)])); aerr != nil {
				return false, false
			}
			return fixed && !truncated, true
		}
		// Multiple branches repeated >= 2 times: the first iteration's branches are still mandatory prefixes.
		if _, aerr := append(out, ..sub[:]); aerr != nil {
			return false, false
		}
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
		return teddy_scan_scalar(t, haystack, 0, false, nil, 0)
	} else {
		if t.fat {
			return teddy_scan_simd(t, haystack, true, false, nil, 0)
		}
		return teddy_scan_simd(t, haystack, false, false, nil, 0)
	}
}

// Budgeted variant of `skip_teddy` for caller-limited searches (`steps > 0`), accounting for both scanned bytes and
// bucket-verification comparisons. Caller guarantees `budget != nil`.
@(cold, require_results)
skip_teddy_budget :: #force_no_inline proc "contextless" (t: ^Teddy, haystack: string, budget: ^Step_Budget) -> int {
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
	work := u64(0)
	k: int
	when kernel.NO_SIMD {
		k = teddy_scan_scalar(t, haystack[:scan_end], 0, true, &work, max_work)
	} else {
		if t.fat {
			k = teddy_scan_simd(t, haystack[:scan_end], true, true, &work, max_work)
		} else {
			k = teddy_scan_simd(t, haystack[:scan_end], false, true, &work, max_work)
		}
	}
	charge_skip_bytes(budget, work)
	return -1 if k < 0 || budget.exceeded else k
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
		if len(s) - i < h.teddy.min_len {
			return -1
		}
		when BUDGET {
			max_work, work_ok := budget_max_work(budget)
			if !work_ok {
				return -1
			}
			work := u64(0)
			hit := teddy_probe_at(h.teddy, s, i, true, &work, max_work)
			charge_skip_bytes(budget, work)
			return i if hit && !budget.exceeded else -1
		} else {
			return i if teddy_match_at(h.teddy, s, i) else -1
		}
	}
	k := skip_teddy_budget(h.teddy, s[i:], budget) when BUDGET else skip_teddy(h.teddy, s[i:])
	return i + k if k >= 0 else -1
}

// Whether any literal in `t` matches `s` starting exactly at `pos`.
@(private = "file", require_results)
teddy_match_at :: #force_no_inline proc "contextless" (t: ^Teddy, s: string, pos: int) -> bool {
	if len(s) - pos < t.min_len {
		return false
	}
	return teddy_probe_at(t, s, pos, false, nil, 0)
}

@(private = "file", require_results)
teddy_probe_at :: #force_inline proc "contextless" (
	t: ^Teddy,
	s: string,
	pos: int,
	$BUDGET: bool,
	work: ^u64,
	max_work: u64,
) -> bool {
	#no_bounds_check c0, c1, c2 := s[pos], s[pos + 1], s[pos + 2]
	bmask := teddy_scalar_mask(t, c0, c1, c2)
	return bmask != 0 && teddy_verify_at(t, s, pos, bmask, BUDGET, work, max_work)
}

@(private = "file", require_results)
teddy_bank_scalar :: #force_inline proc "contextless" (t: ^Teddy, bank: int, c0, c1, c2: u8) -> u8 #no_bounds_check {
	bk := t.banks[bank]
	lo0, hi0 := transmute([16]u8)bk.lo0, transmute([16]u8)bk.hi0
	lo1, hi1 := transmute([16]u8)bk.lo1, transmute([16]u8)bk.hi1
	lo2, hi2 := transmute([16]u8)bk.lo2, transmute([16]u8)bk.hi2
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
teddy_scan_scalar :: proc "contextless" (
	t: ^Teddy,
	s: string,
	start: int,
	$BUDGET: bool,
	work: ^u64,
	max_work: u64,
) -> int {
	limit := len(s) - t.min_len
	for pos := start; pos <= limit; pos += 1 {
		when BUDGET {
			if work^ >= max_work {
				return -1
			}
			work^ += 1
		}
		if teddy_probe_at(t, s, pos, BUDGET, work, max_work) {
			return pos
		}
	}
	return -1
}

when !kernel.NO_SIMD {
	@(private = "file")
	TEDDY_FEATURES :: kernel.FEATURES[kernel.Tier(0)] when ODIN_ARCH == .amd64 else ""

	@(private = "file", require_results, enable_target_feature = TEDDY_FEATURES)
	teddy_bank_simd :: #force_inline proc "contextless" (lo0, hi0, lo1, hi1, lo2, hi2, l0, h0, l1, h1, l2, h2: V) -> V {
		return simd.bit_and(
			simd.bit_and(
				simd.bit_and(kernel.lookup16(kernel.Tier(0), lo0, l0), kernel.lookup16(kernel.Tier(0), hi0, h0)),
				simd.bit_and(kernel.lookup16(kernel.Tier(0), lo1, l1), kernel.lookup16(kernel.Tier(0), hi1, h1)),
			),
			simd.bit_and(kernel.lookup16(kernel.Tier(0), lo2, l2), kernel.lookup16(kernel.Tier(0), hi2, h2)),
		)
	}

	@(private = "file", require_results, enable_target_feature = TEDDY_FEATURES)
	teddy_scan_simd :: #force_no_inline proc "contextless" (
		t: ^Teddy,
		s: string,
		$FAT, $BUDGET: bool,
		work: ^u64,
		max_work: u64,
	) -> int #no_bounds_check {
		p := raw_data(s)
		n := len(s)
		i := 0
		ba := t.banks[0]
		lo0a, hi0a, lo1a, hi1a, lo2a, hi2a := ba.lo0, ba.hi0, ba.lo1, ba.hi1, ba.lo2, ba.hi2
		when FAT {
			bb := t.banks[1]
			lo0b, hi0b, lo1b, hi1b, lo2b, hi2b := bb.lo0, bb.hi0, bb.lo1, bb.hi1, bb.lo2, bb.hi2
		}
		low_mask := V(0x0F)
		four := V(4)
		for ; i + 18 <= n; i += 16 {
			when BUDGET {
				if work^ >= max_work {
					return -1
				}
				work^ += 16
			}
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
					if teddy_verify_at(t, s, i + j, bmask, BUDGET, work, max_work) {
						return i + j
					}
					when BUDGET {
						if work^ >= max_work {
							return -1
						}
					}
				}
			}
		}
		return teddy_scan_scalar(t, s, i, BUDGET, work, max_work)
	}
}

@(private = "file", require_results)
teddy_verify_at :: #force_inline proc "contextless" (
	t: ^Teddy,
	s: string,
	pos: int,
	bmask: u16,
	$BUDGET: bool,
	work: ^u64,
	max_work: u64,
) -> bool {
	rem := len(s) - pos
	for m := bmask; m != 0; m &= m - 1 {
		b := intrinsics.count_trailing_zeros(m)
		#no_bounds_check lo := int(t.bucket_lo[b])
		#no_bounds_check hi := int(t.bucket_hi[b])
		for k in lo ..< hi {
			#no_bounds_check lit := t.literals[k]
			when BUDGET {
				if work^ >= max_work {
					return false
				}
				work^ += u64(len(lit))
			}
			if rem >= len(lit) && s[pos:pos + len(lit)] == lit {
				return true
			}
		}
	}
	return false
}
