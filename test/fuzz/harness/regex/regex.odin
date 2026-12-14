package fuzz_regex

import "base:runtime"
import "core:c"
import "core:mem"
import "core:unicode/utf8"
import fc "fuzz:harness/common"
import "stury:lib/base/regex"

// Engine-free minimal-counter harness: Direct fuzzing of stury:lib/base/regex across
// Oniguruma, ECMA-262, I-Regexp, and I-Regexp-Anchored — DFA vs VM differential across
// all capture slots, capture span bounds, and `regex.sample` generation.
@(export)
stury_fuzz_regex :: proc "c" (ptr: [^]u8, n: c.size_t) {
	fc.fuzz_dispatch(ptr, n, "regex", run_regex)
}

@(private = "file")
run_regex :: proc(cur: ^fc.Cursor, alloc: runtime.Allocator) {
	if fc.cursor_remaining(cur) < 3 {
		return
	}
	flags_b, _ := fc.cursor_u8(cur)
	opts_b, _ := fc.cursor_u8(cur)
	pat_bytes, subj_bytes := fc.cursor_split_nul(cur)
	if len(pat_bytes) > 1024 || len(subj_bytes) > 4096 {
		return
	}

	syntaxes := [4]regex.Syntax{.Oniguruma, .Ecma, .I_Regexp, .I_Regexp_Anchored}
	syntax := syntaxes[flags_b & 0x03]
	rflags := regex.Flags{}
	if syntax == .Oniguruma {
		rflags.fold = (flags_b & 0x04) != 0
		rflags.multiline = (flags_b & 0x08) != 0
		rflags.dotall = (flags_b & 0x10) != 0
		rflags.extend = (flags_b & 0x20) != 0
		rflags.longest = (opts_b & 0x01) != 0
		rflags.not_empty = (opts_b & 0x02) != 0
	}

	pattern := string(pat_bytes)
	subject := string(subj_bytes)
	start := int(opts_b) % (len(subject) + 1)
	steps := u64(500) if (flags_b & 0xC0) == 0xC0 else u64(5_000)

	// Exercise `regex.sample` on ECMA patterns and verify valid UTF-8 & bounded length.
	if syntax == .Ecma && len(pattern) <= 256 && (opts_b & 0x04) != 0 {
		rng_state := u64(flags_b) * 0x9E3779B97F4A7C15 + u64(opts_b) + 1
		if sample_s, serr := regex.sample(pattern, &rng_state, int(opts_b & 0x03), int((opts_b >> 3) & 0x07), alloc, alloc); serr.kind == .None {
			defer delete(sample_s, alloc)
			if !utf8.valid_string(sample_s) {
				fc.fuzz_abort("regex.sample produced invalid UTF-8")
			}
			if len(sample_s) > 4096 {
				fc.fuzz_abort("regex.sample exceeded 4096 bytes (%d)", len(sample_s))
			}
		}
	}

	arena1: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena1, alloc, alloc, block_size = 4096, out_band_size = 1024)
	defer mem.dynamic_arena_destroy(&arena1)
	a1 := mem.dynamic_arena_allocator(&arena1)

	re_dfa, cerr := regex.compile(pattern, syntax, rflags, a1, alloc, automaton = true, spans = true)
	if cerr.kind != .None {
		return
	}

	scratch, serr := regex.scratch_make(alloc)
	if serr.kind != .None {
		return
	}
	defer regex.scratch_destroy(&scratch)

	// 1. Boolean search (no caps) under step budget.
	found_dfa, err_dfa := regex.search(&re_dfa, subject, start, nil, &scratch, steps)

	// 2. Capture-span search (also toggling `ncaps = 2` for DFA 2-slot span fast path).
	ncaps := min(2 * len(re_dfa.names), 32)
	if (opts_b & 0x80) != 0 && ncaps > 2 {
		ncaps = 2
	}
	caps_buf: [32]int
	caps_dfa := caps_buf[:ncaps]
	found_caps, err_caps := regex.search(&re_dfa, subject, start, caps_dfa, &scratch, steps)
	if err_caps.kind == .None && found_caps {
		for i := 0; i + 1 < len(caps_dfa); i += 2 {
			lo, hi := caps_dfa[i], caps_dfa[i + 1]
			if lo == -1 && hi == -1 {
				continue
			}
			if lo < 0 || hi < lo || hi > len(subject) {
				fc.fuzz_abort("regex(%v): invalid capture span [%d, %d) for len=%d", syntax, lo, hi, len(subject))
			}
		}
		if err_dfa.kind == .None && !found_dfa {
			fc.fuzz_abort("regex(%v): search(caps) matched but search(nil) returned false", syntax)
		}
	} else if err_caps.kind == .None && err_dfa.kind == .None && found_dfa && !found_caps {
		fc.fuzz_abort("regex(%v): search(nil) matched but search(caps) returned false", syntax)
	}

	// 3. Differential oracle: DFA vs backtracking VM across boolean match and all capture slots.
	if re_dfa.dfa != nil && err_dfa.kind == .None {
		arena2: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena2, alloc, alloc, block_size = 4096, out_band_size = 1024)
		defer mem.dynamic_arena_destroy(&arena2)
		a2 := mem.dynamic_arena_allocator(&arena2)

		re_vm, cerr2 := regex.compile(pattern, syntax, rflags, a2, alloc, automaton = false, spans = false)
		if cerr2.kind == .None {
			found_vm, err_vm := regex.search(&re_vm, subject, start, nil, &scratch, steps)
			if err_vm.kind == .None && found_vm != found_dfa {
				fc.fuzz_abort("regex(%v): DFA found=%v != VM found=%v (start=%d)", syntax, found_dfa, found_vm, start)
			}
			if err_caps.kind == .None && ncaps >= 2 {
				caps_vm_buf: [32]int
				caps_vm := caps_vm_buf[:ncaps]
				fvm2, evm2 := regex.search(&re_vm, subject, start, caps_vm, &scratch, steps)
				if evm2.kind == .None {
					if fvm2 != found_caps {
						fc.fuzz_abort("regex(%v): DFA caps found=%v != VM caps found=%v", syntax, found_caps, fvm2)
					}
					if fvm2 {
						for i := 0; i < ncaps; i += 1 {
							if caps_vm[i] != caps_dfa[i] {
								fc.fuzz_abort(
									"regex(%v): DFA cap[%d]=%d != VM cap[%d]=%d",
									syntax, i, caps_dfa[i], i, caps_vm[i],
								)
							}
						}
					}
				}
			}
		}
	}
}
