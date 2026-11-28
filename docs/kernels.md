# SIMD Kernels (`lib/base/kernel`)

`lib/base/kernel` provides the format-neutral SIMD primitives underneath every parser, scanner, and serializer in `stury`. It has no knowledge of JSON, XML, CSV, or any other format, makes no heap allocations, and has zero OS dependencies (Layer 0 freestanding).

At a high level, the package turns 64-byte chunks of input into 64-bit bitmasks (`u64`) and handles bulk byte-level work — searching, counting, whitespace skipping, UTF-8 validation, byte-set matching, and lane compaction. Format parsers then operate on those `u64` bitmasks with scalar bit operations (`ctz`, `blsr`, shifts, and masks).

---

## Design Overview

Two ideas shape the entire package:

1. **64-byte logical blocks everywhere.** Every SIMD primitive works on 64 bytes at a time so one block maps cleanly to one `u64` bitmask (one bit per byte).
2. **128-bit walks, tiered 256-bit bulk loops.** Format state machines ("walks") use 16-byte SIMD operations on every CPU (ARM64 NEON, x86-64 SSE4.2, WebAssembly SIMD128). Only long, linear bulk loops — string scans, whole-slice byte searches, counts, UTF-8 validation, regex prefiltering, and CSV framing — dispatch to 32-byte AVX2 + PCLMULQDQ on x86-64 CPUs that support it.

Keeping walks at 128 bits avoids register-width transitions inside tail-called state machines and keeps x86-64 binaries portable across any x86-64-v2 machine without duplicating the format parsers.

---

## The 64-Byte `Block`

```odin
Block :: [4]#simd[16]u8
```

A `Block` holds either 64 raw input bytes or 64 lane masks (`0x00` or `0xFF`). It is represented as four 16-byte vectors rather than `#simd[64]u8` so that it always passes in the same registers across calls between procedures compiled with different x86 target features — even at `-o:none` where helper calls are not inlined.

Inside a kernel, a `Block` is transmuted to whichever shape compiles best on the current target:

- `#simd[64]u8` on x86-64 (LLVM splits this into four XMM or two YMM registers).
- `[4]#simd[16]u8` on ARM64 and WebAssembly (keeps 16-byte NEON/v128 instruction selection predictable).
- `[64 / VECTOR_BYTES[T]]#simd[VECTOR_BYTES[T]]u8` in tier-parameterized loops (`classes`, `utf8`, `byte_set`, `count_lanes`) so each step processes one native hardware vector.

---

## Execution Tiers and Runtime Dispatch

Every kernel that benefits from wider registers or optional instructions accepts a compile-time `$T: Tier` parameter:

| Target | Tiers | Vector Width | Features |
|---|---|---|---|
| `amd64` | `.V2` (floor) | 16 bytes | `ssse3,sse4.1,sse4.2,popcnt` |
| `amd64` | `.V3` | 32 bytes | `avx,avx2,bmi,bmi2,popcnt,pclmul,-slow-unaligned-mem-32` |
| `arm64` | `.Base` | 16 bytes | NEON (+ `aes` / `pmull` on Apple Silicon or when `+aes` is enabled) |
| `wasm32` / `wasm64p32` | `.Base` | 16 bytes or scalar | `simd128` when enabled, scalar byte loops otherwise |
| Other (`riscv64`, etc.) | `.Base` | scalar | Scalar byte loops for scans/UTF-8/lookup and OR-reductions for `all_zero`/`is_ascii*` |

### How Detection Works on x86-64

`tier()` and `caps()` share a single relaxed-atomic `u32` (`cached_caps`). On the first call, `detect_caps()` queries `CPUID` (leaves 0, 1, and 7) and checks `XSAVE` + `OSXSAVE` before executing `xgetbv(0)` to confirm the OS saves YMM (and ZMM) register state. It caches:

- Bit 31 (`CAPS_CACHED`): cache initialized.
- Bit 30 (`CAPS_V3`): whether all `.V3` features are available (`tier()` only needs one load and one bit test on the fast path).
- Bits 0–29: individual `Cap` flags (`Ssse3` through `Avx512_Vbmi2`/`Vpclmul`) exposed via `caps()` for future non-monotonic feature checks.

Passing `-define:TIER=0` or `-define:TIER=1` at compile time hard-wires `tier()` and `caps()` with zero runtime probing, which is used by the test suite and freestanding fixed-target builds.

### Writing a Tiered Bulk Loop

Callers write the hot loop once as a `#force_inline` generic over `$T: kernel.Tier`, wrap it in one `#force_no_inline` procedure per tier annotated with `@(enable_target_feature = kernel.FEATURES[T])`, and dispatch once outside the loop:

```odin
loop :: #force_inline proc "contextless" ($T: kernel.Tier, src: []u8) -> int {
	// Calls kernel.classes(T, ...), kernel.prefix_xor(T, ...), etc.
}

when ODIN_ARCH == .amd64 {
	@(enable_target_feature = kernel.FEATURES[.V2])
	loop_v2 :: #force_no_inline proc "contextless" (src: []u8) -> int { return loop(.V2, src) }

	@(enable_target_feature = kernel.FEATURES[.V3])
	loop_v3 :: #force_no_inline proc "contextless" (src: []u8) -> int { return loop(.V3, src) }

	run :: proc "contextless" (src: []u8) -> int {
		if len(src) < 64 {
			return loop(.V2, src) // short inputs stay inline on the x86-64-v2 floor
		}
		return loop_v3(src) if kernel.tier() == .V3 else loop_v2(src)
	}
} else {
	run :: proc "contextless" (src: []u8) -> int { return loop(.Base, src) }
}
```

Several Odin/LLVM constraints dictate this exact pattern:

- **Feature isolation:** `#force_no_inline` keeps `.V3` VEX instructions strictly inside `*_v3` functions so floor-tier code never executes AVX instructions on a `.V2`-only CPU.
- **Concrete feature shims:** Hardware intrinsics (`lookup_v2`, `lookup_v3`, `clmul_prefix_xor`, `pmull_prefix_xor`) live in tiny non-generic procedures without `#force_inline`, because Odin forbids force-inlining a target-feature procedure into an unannotated generic body. LLVM still inlines them at `-o:speed` whenever the enclosing wrapper carries the same features.
- **No split 32-byte loads:** `.V3` includes `-slow-unaligned-mem-32`. Without it, LLVM inherits Odin's default x86-64 CPU tuning and splits every unaligned 32-byte load into two 16-byte loads.

---

## Core Optimizations

### Mask Packing (`pack` and `pack_n`)

Turning 64 byte-wide comparison masks (`0x00` or `0xFF`) into a single `u64` bitmask is the bridge between SIMD and scalar parsing:

- **x86-64:** Compiles directly to `pmovmskb` / `vpmovmskb` (4 instructions on SSE, 2 on AVX2).
- **WebAssembly SIMD128:** Packs each 16-byte register independently with `i8x16.bitmask` and shifts them into a `u64`, avoiding an LLVM Wasm backend limitation on 64-lane widens. Similarly, `eq`, `below`, and `has` operate per 16-byte register on Wasm so compares fold directly into `i8x16.bitmask` without extra `i8x16.lt_s` sign-extraction instructions.
- **ARM64 NEON:** NEON has no `pmovmskb` equivalent. Instead, `pack` weights each lane within its byte by `{1, 2, 4, 8, 16, 32, 64, 128}` and runs three rounds of pairwise additions (`addp.16b`), collapsing 64 bytes into 8 bytes (`u64`):
  - Weights are applied with `simd.min` rather than `simd.bit_and`. With `bit_and`, LLVM merges the mask constant into `has(...)`, breaking a single `cmtst` into three instructions (`and`, `cmeq`, `bic`).
  - `addp` is declared as an opaque LLVM intrinsic (`llvm.aarch64.neon.addp.v16i8`) because `simd.pairwise_add` lets LLVM rewrite the final round into `xtn` + `uzp2` + `add`, slowing byte scans.
  - `pack_n` packs 2 to 4 masks together and shares the third `addp` round across pairs of masks, cutting the final reduction cost in half for multi-character format scans.
- **16-byte short lanes (`first_lane16` / `last_lane16`):** On NEON, a narrowing shift (`shrn` on 16-bit lanes) compresses 16 masks to 4 bits per lane in a single `u64`, then `ctz >> 2` or `(63 - clz) >> 2` yields the lane index directly.

### Byte Classification (`Nibble_Table` and `Byte_Set`)

When a parser needs to classify bytes into multiple character classes at once, running one comparison per byte value scales linearly with the number of characters. `kernel` uses two nibble-lookup schemes:

1. **`Nibble_Table` + `classes` (compile-time constant tables):** Two 16-byte vectors (`lo` and `hi`) classify every byte via `lo[b & 15] & hi[b >> 4]` — two byte shuffles (`pshufb` / `vpshufb` / `tbl` / `i8x16.swizzle`) and one `AND` per hardware vector, regardless of how many characters are in the sets. Membership is exact whenever all distinct non-empty `(class, low-nibble-subset)` buckets fit in 8 bits. Format walks use this for structural characters, escapes, and HTML tokenization, while keeping quote and backslash checks on `eq` so blocks inside strings can skip `classes` entirely.
2. **`Byte_Set` + `index_set` (runtime regex prefilter):** Built from an arbitrary 256-bit bitmap (`[4]u64`). If the set has at most 8 distinct non-empty high-nibble rows, `byte_set` automatically packs it into the 2-lookup bucket layout; otherwise it falls back to an exact 3-lookup general layout (`low[h]` for low nibbles `0..7`, `high[h]` for `8..15`, masked by `NIBBLE_BITS`). The choice is hoisted outside the scan loop.

### Escape Runs and Quote Parity (`escaped` and `prefix_xor`)

- **`escaped(escape, &odd)`** finds every byte preceded by an odd run of escape characters (such as `\` in JSON) in constant time regardless of run length. By masking out bit 0 when a prior block ended on an odd run, then subtracting `candidates` from `(candidates << 1) | 0xAAAA...`, arithmetic borrow propagates through every contiguous run of backslashes in a single add/sub chain. The carry out of bit 63 updates `odd^` for the next block.
- **`prefix_xor(T, mask)`** turns a bitmask of unescaped quotes into a bitmask of quoted spans (bit `i` = XOR of bits `0..=i`). On `.V3` (`pclmulqdq`) and ARM64 with `PMULL` (`vmull_p64`), this is a single carry-less multiplication by `~u64(0)`. On `.V2` and other targets without carry-less multiply, it falls back to the classic 6-step shift-and-XOR cascade.

### Whole-Slice Scans and Whitespace

- **`index_byte` / `last_index_byte`:** Scan 64 bytes at a time, then 16 bytes at a time, then a page-safe masked 16-byte `head16` load (with a scalar byte fallback only at page boundaries or under sanitizers). On x86-64, slices shorter than 64 bytes stay inline on `.V2` to avoid dispatch overhead.
- **`count_byte` / `count_chars`:** Accumulate per-lane match masks (`0x00` or `0xFF`, so subtracting adds `1` per hit) inside 8-bit SIMD lanes for up to 255 blocks before widening and horizontally summing. On x86-64, each vector is reduced separately so LLVM lowers the sum to `psadbw`/`vpsadbw`. For `count_chars`, UTF-8 continuation bytes (`0x80..0xBF`) are identified in one signed comparison: `i8(b) < -64`.
- **`skip_ws`:** Checks up to 4 bytes scalar first (most whitespace runs between tokens are 1–2 bytes), then switches to 64-byte SIMD blocks. Because `' '` (`0x20`), `'\t'` (`0x09`), `'\n'` (`0x0A`), and `'\r'` (`0x0D`) all have distinct low nibbles (`0, 9, 10, 13`), one 16-byte lookup (`WS_BY_LOW`) XORed with the input produces `0` for every whitespace byte and non-zero for everything else. On x86-64, `pshufb` naturally ignores bits 4–6 and zeroes bytes `>= 0x80` (none of which are whitespace), saving the `b & 0x0F` mask instruction.

### UTF-8 Validation

UTF-8 validation implements the Keiser-Lemire three-nibble-table algorithm (`BEFORE_HIGH`, `BEFORE_LOW`, `OWN_HIGH`) over each tier's native register width:

- **ASCII fast path:** When a 64-byte block is all ASCII (`is_ascii`), `utf8_next` skips all table lookups. An ASCII block after another ASCII block does zero work; an ASCII block after a non-ASCII block only checks `open_sequence` to make sure no multi-byte sequence was truncated across the boundary.
- **Error accumulation:** Errors are ORed into the first lane group of `Utf8_State.err` without branching inside the loop, and tested once at the end (`utf8_ok`) or at a string stop (`utf8_stop`).
- **Block-wide `Utf8_State` (192 bytes):** `prev`, `err`, and `lead` are stored as 64-byte vectors rather than register-width vectors because narrower state prevents LLVM from folding 32-byte lane rotations on `.V3`. Only the active end registers are updated via `put_register`.
- **Overlapping loads vs. shifts:** In whole-slice `utf8_blocks`, 16-byte tiers (ARM64 NEON, x86 `.V2`, Wasm SIMD128) read the bytes 1–3 positions earlier via unaligned overlapping loads (`p[j + i*16 - 3:]`), which is faster than cross-register shifts. On `.V3` (32-byte), LLVM splits overlapping 32-byte loads through general-purpose registers, so `.V3` uses in-register rotations (`before`).
- **Targets without hardware SIMD:** On `NO_SIMD` targets (all but `amd64`, `arm64`, and Wasm `simd128` — e.g. scalar Wasm and `riscv64`), emulating 16-byte shuffles causes severe code-size blowup, so `utf8_valid` switches to a compact 8-byte-ASCII-skipping scalar RFC 3629 validator (`utf8_valid_scalar`), and `all_zero` / `is_ascii` / `is_ascii16` reduce lanes via OR instead of extracting a packed bitmask.

### Lane Compaction (`compress`)

`compress(b, keep, out)` packs only the bytes selected by `keep` contiguously into `out` (used by dense JSON writing to strip whitespace in one pass):

- One vector `count_ones` computes how many bytes each of the eight 8-byte chunks keeps.
- Multiplying the packed byte counts by `0x0101_0101_0101_0101` computes all eight output write offsets in parallel in a single scalar multiply.
- A 2 KiB read-only table (`KEEP_LANES[256]`) maps each 8-bit mask to the shuffle indices that pack its kept lanes to the front; `lookup` gathers 16 lanes at a time and writes two overlapping 8-byte stores per register.

Because the SIMD path always executes eight 8-byte stores (even when `keep == 0`), callers must provide at least 64 writable bytes at `out`.

### Page-Safe Over-Reads and Short Copies

Tail handling near the end of an input avoids slow byte-by-byte fallbacks without risking segfaults:

- **`over_read(p, size)`** checks `p != nil && (uintptr(p) & 4095) <= 4096 - size`. Since virtual memory protection operates at 4 KiB page granularity, a load starting at a readable byte `p` that does not cross a 4 KiB boundary cannot fault. Under sanitizers (`ODIN_SANITIZER_FLAGS != {}`), `over_read` always returns `false` so AddressSanitizer never sees out-of-slice reads.
- **`head16` and `load_padded`** use `over_read` to do a single masked vector load (`LIVE_LANES[64 - n:]`) whenever safe, falling back to a stack copy into a zeroed 64-byte buffer only in the last 15/63 bytes of a page or under sanitizers.
- **`copy_short`** copies short non-overlapping strings (up to 32 bytes) using two overlapping unaligned loads/stores of width 16, 8, or 4 bytes (`load16`/`store16`, `u64`, `u32`), avoiding `memcpy` call overhead on short keys and scalar copies.

---

## Testing and Verification

Because several invariants only manifest at specific optimization levels or CPU tiers, changes to `lib/base/kernel` should be verified across:

- **Multiple optimization levels (`-o:none`, `-o:minimal`, `-o:speed`):** `-o:none` catches ABI mismatches when `#force_inline` helpers are not inlined; `-o:speed` catches over-read / optimizer regressions and LLVM codegen changes.
- **x86-64 tier isolation:** Disassembles compiled object files to verify zero VEX (`v*`) instructions leak into `.V2`/floor symbols while confirming `.V3` loops are present and inlined.
- **x86-64 tier execution (`-define:TIER=0`, `-define:TIER=1`, and auto-detect):** Exercises both forced tiers and runtime CPUID/`xgetbv(0)` detection (including concurrent thread-safety tests on the atomic cache).
- **Virtual guard pages:** Places inputs immediately before an unmapped page (`virtual.protect(..., {})`) to verify `head16`, `load_padded`, and every scan never fault at page boundaries.
- **Cross-target strict checks:** `darwin_arm64`, `linux_arm64`, `linux_amd64`, `windows_amd64`, `linux_riscv64`, `freestanding_amd64_sysv`, `freestanding_wasm32` (with and without `simd128`), and `wasi_wasm32`.
