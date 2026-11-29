# Layer 0 Primitives (`lib/base/kernel`, `lib/base/spell`)

`lib/base/kernel` and `lib/base/spell` form stury's Layer 0 foundation underneath every parser, scanner, serializer, typed decoder, query engine, and schema validator. Both packages are format-neutral, perform zero heap allocations, have zero OS dependencies (freestanding), use the `"contextless"` calling convention on public procedures, hold no global mutable state (aside from `kernel`'s read-once CPUID cache), and require little-endian byte order (enforced at compile time with `#panic`).

---

## SIMD Kernels (`lib/base/kernel`)

`lib/base/kernel` turns 64-byte chunks of input into 64-bit bitmasks (`u64`) and performs bulk byte-level work — searching (single bytes, byte sets, and substrings), counting, whitespace skipping, ASCII prefix scanning, UTF-8 validation, byte-set matching, and lane compaction. Format parsers operate on those `u64` bitmasks with scalar bit operations (`ctz`, `blsr`, shifts, and masks).

### Design Overview and the 64-Byte `Block`

Two ideas shape the package:

1. **64-byte logical blocks everywhere.** Every SIMD primitive works on 64 bytes at a time so one block maps cleanly to one `u64` bitmask (one bit per byte).
2. **128-bit walks, tiered 256-bit bulk loops.** Format state machines ("walks") use 16-byte SIMD operations on every CPU (ARM64 NEON, x86-64 SSE4.2, WebAssembly SIMD128). Only long, linear bulk loops — string scans, whole-slice byte searches, counts, UTF-8 validation, regex prefiltering, and CSV framing — dispatch to 32-byte AVX2 + PCLMULQDQ on x86-64 CPUs that support it. Keeping walks at 128 bits avoids register-width transitions inside tail-called state machines and keeps x86-64 binaries portable across any x86-64-v2 machine without duplicating format parsers.

```odin
Block :: [4]#simd[16]u8
```

A `Block` holds either 64 raw input bytes or 64 lane masks (`0x00` or `0xFF`). Representing it as four 16-byte vectors rather than `#simd[64]u8` guarantees identical register passing across calls between procedures compiled with different x86 target features — even at `-o:none` where helpers are not inlined. Inside a kernel, a `Block` is transmuted to whichever shape compiles best on the active target:

- `#simd[64]u8` on x86-64 (LLVM splits this into four XMM or two YMM registers).
- `[4]#simd[16]u8` on ARM64 and WebAssembly (keeps 16-byte NEON/v128 instruction selection predictable).
- `[64 / VECTOR_BYTES[T]]#simd[VECTOR_BYTES[T]]u8` in tier-parameterized loops (`classes`, `utf8`, `byte_set`, `count_lanes`) so each step processes one native hardware vector.

### Execution Tiers, `NO_SIMD`, and Runtime Dispatch

Every kernel that benefits from wider registers or optional instructions accepts a compile-time `$T: Tier` parameter:

| Target | Tiers | Vector Width | Features |
|---|---|---|---|
| `amd64` | `.V2` (floor) | 16 bytes | `ssse3,sse4.1,sse4.2,popcnt` |
| `amd64` | `.V3` | 32 bytes | `avx,avx2,bmi,bmi2,popcnt,pclmul,-slow-unaligned-mem-32` |
| `arm64` | `.Base` | 16 bytes | NEON (+ `aes` / `pmull` on Apple Silicon or when `+aes` is enabled) |
| `wasm32` / `wasm64p32` | `.Base` | 16 bytes or scalar | `simd128` when enabled, `NO_SIMD` scalar fallback otherwise |
| Other (`riscv64`, etc.) | `.Base` | scalar | `NO_SIMD` scalar fallback |

**`NO_SIMD` compile-time fallback:**

```odin
NO_SIMD :: !(ODIN_ARCH == .amd64 || ODIN_ARCH == .arm64 || (IS_WASM && intrinsics.has_target_feature("simd128")))
```

Emulating 16-byte shuffles on scalar targets causes severe code-size blowup, so `NO_SIMD` switches bulk kernels to compact scalar paths at compile time:

- **Scans and whitespace:** `index_byte`, `last_index_byte`, `count_byte`, `count_chars`, `skip_ws`, and `index_set` run scalar byte loops; `index_bytes` pairs `index_byte` with 8-byte `load8` interior checks.
- **ASCII and UTF-8:** `ascii_prefix` skips the 16-byte SIMD loop and starts at the 8-byte `load8` loop; whole-slice UTF-8 validation runs a scalar RFC 3629 validator (`utf8_valid_scalar`).
- **Compaction and short copies:** `compress` runs a scalar bit-scan loop (`m &= m - 1`) and omits the 2 KiB `KEEP_LANES` table; `copy_short` replaces 16–32 byte vector loads/stores with four overlapping unaligned `u64` loads/stores.
- **Internal lane ops:** `lookup` indexes a `[16]u8` array directly instead of `simd.runtime_swizzle`, and `is_ascii16` / `all_zero` reduce lanes via `simd.reduce_or` rather than extracting bitmasks.

**x86-64 runtime detection:** `tier()` reads a file-private relaxed-atomic `u8` (`cached_tier`: `0` until probed, then `u8(tier) + 1`). On the first call, file-private `detect_tier()` directly probes `CPUID` (leaves 0, 1, and 7) for `.V3` support — requiring leaf 1 `ECX` (`PCLMUL`, `SSSE3`, `SSE4.1`, `SSE4.2`, `POPCNT`, `XSAVE`, `OSXSAVE`, `AVX`), `xgetbv(0) & 0x6 == 0x6` to confirm the OS saves YMM state, and leaf 7 `EBX` (`BMI1`, `AVX2`, `BMI2`) — and stores `u8(tier) + 1`. Passing `-define:TIER=0` or `-define:TIER=1` at compile time hard-wires `tier()` with zero runtime probing.

**Writing a tiered bulk loop:** Callers write the hot loop once as a `#force_inline` generic over `$T: kernel.Tier`, wrap it in one `#force_no_inline` procedure per tier annotated with `@(enable_target_feature = kernel.FEATURES[T])`, and dispatch once outside the loop (keeping inputs `< 64` bytes inline on `.V2`):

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
			return loop(.V2, src)
		}
		return loop_v3(src) if kernel.tier() == .V3 else loop_v2(src)
	}
} else {
	run :: proc "contextless" (src: []u8) -> int { return loop(.Base, src) }
}
```

Three Odin/LLVM constraints dictate this pattern:

- **Feature isolation:** `#force_no_inline` keeps `.V3` VEX instructions strictly inside `*_v3` functions so floor-tier code never executes AVX on a `.V2`-only CPU.
- **Concrete feature shims:** Hardware intrinsics (`lookup_v2`, `lookup_v3`, `clmul_prefix_xor`, `pmull_prefix_xor`) live in tiny non-generic procedures without `#force_inline`, because Odin forbids force-inlining a target-feature procedure into an unannotated generic body. LLVM still inlines them at `-o:speed` whenever the enclosing wrapper carries the same features.
- **No split 32-byte loads:** `.V3` includes `-slow-unaligned-mem-32`; without it, LLVM inherits Odin's default x86-64 tuning and splits unaligned 32-byte loads into two 16-byte loads.

### Core Optimizations

#### Mask Packing (`pack`, `pack_n`, and Whole-Vector Tests)

Turning 64 byte-wide comparison masks (`0x00` or `0xFF`) into a single `u64` bitmask bridges SIMD and scalar parsing:

- **x86-64:** Compiles directly to `pmovmskb` / `vpmovmskb` (4 instructions on SSE, 2 on AVX2).
- **WebAssembly SIMD128:** Packs each 16-byte register independently with `i8x16.bitmask` and shifts them into a `u64`, avoiding an LLVM Wasm backend limitation on 64-lane widens. `eq` operates per 16-byte register on ARM64 and Wasm, `below` on Wasm, and `has` on all targets — folding Wasm compares into `i8x16.bitmask` without extra sign-extraction instructions and lowering `any_lane(has(...))` to `ptest`/`vptest` on x86-64.
- **ARM64 NEON:** Weights each lane within its byte by `{1, 2, 4, 8, 16, 32, 64, 128}` and runs three rounds of pairwise additions (`addp.16b`), collapsing 64 bytes into 8 bytes (`u64`):
  - Weights use `simd.min` rather than `simd.bit_and`; with `bit_and`, LLVM merges the mask constant into `has(...)`, breaking a single `cmtst` into `and`, `cmeq`, and `bic`.
  - `addp` is declared as an opaque LLVM intrinsic (`llvm.aarch64.neon.addp.v16i8`) so LLVM does not rewrite the final round into `xtn` + `uzp2` + `add`.
  - `pack_n` packs 2 to 4 masks together and shares the third `addp` round across pairs, halving the final reduction cost for multi-character format scans.
- **16-byte short lanes (`first_lane16`, `last_lane16`):** On NEON, a narrowing shift (`shrn` on 16-bit lanes) compresses 16 `0x00`/`0xFF` masks to 4 bits per lane in one `u64` (top-bit-only `0x80` masks are invalid), then `ctz >> 2` or `(63 - clz) >> 2` yields the lane index directly. Elsewhere, `first_lane16` ORs bit 16 as a sentinel onto `extract_msbs` so `ctz` returns 16 when all lanes are zero.
- **Whole-vector tests:** `is_ascii` ORs two 32-byte halves into one 32-byte `extract_msbs` on x86-64 and reduces four 16-byte vectors into `is_ascii16` elsewhere (`reduce_max < 0x80` on ARM64, `extract_msbs == 0` on Wasm SIMD128, `reduce_or & 0x80 == 0` under `NO_SIMD`). `any_lane` and `any_lane16` negate `is_ascii` / `is_ascii16` on `0x00`/`0xFF` masks. `all_zero` lowers to `reduce_max == 0` on ARM64, `v128.any_true` on Wasm SIMD128, and `reduce_or == 0` (`ptest` on x86-64, OR tree under `NO_SIMD`) elsewhere.

#### Byte Classification (`Nibble_Table`, `Byte_Set`, `control_or_high16`)

1. **`Nibble_Table` + `classes` (compile-time tables):** Two 16-byte vectors (`lo` and `hi`, 32 bytes total) classify every byte via `lo[b & 15] & hi[b >> 4]` — two byte shuffles (`pshufb` / `vpshufb` / `tbl` / `i8x16.swizzle`) and one `AND` per hardware vector, independent of character count. `has(c, bits)` tests whether any bit in `bits` is set per lane, and `either(a, b)` ORs two lane-mask blocks. Membership is exact whenever all distinct non-empty `(class, low-nibble-subset)` buckets fit in 8 bits. Format walks keep quote and backslash checks on `eq` so blocks inside strings skip `classes` entirely.
2. **`Byte_Set` + `index_set` (runtime regex prefilter):** `byte_set(members)` compiles an arbitrary `[4]u64` bitmap into a 48-byte `Byte_Set`. If the set has at most 8 distinct non-empty high-nibble rows, it packs into the 2-lookup bucket layout; otherwise it falls back to an exact 3-lookup layout (`low[h]` for low nibbles `0..7`, `high[h]` for `8..15`, masked by `NIBBLE_BITS`), with the choice hoisted outside the loop.
3. **`control_or_high16(v, $del)`:** Marks control bytes (`< 0x20`), non-ASCII bytes (`>= 0x80`), and optionally `0x7F` via a single signed 16-byte compare (`i8(v) < 0x20`, or `i8(v + 1) < 0x21`).

#### Escape Runs and Quote Parity (`escaped`, `prefix_xor`)

- **`escaped(escape, &odd)`:** Finds every non-escape byte preceded by an odd run of escape bytes in constant time (`odd^` must be `0` or `1`). Masking bit 0 when a prior block ended on an odd run and subtracting `candidates` from `(candidates << 1) | 0xAAAA...` propagates borrow through every contiguous run in a single add/sub chain; the carry out of bit 63 updates `odd^`.
- **`prefix_xor(T, mask)`:** Turns an unescaped-quote bitmask into a quoted-span bitmask (bit `i` = XOR of bits `0..=i`). On `.V3` (`pclmulqdq`) and ARM64 with `PMULL` (`ODIN_OS == .Darwin` or `+aes`, via `vmull_p64`), this is one carry-less multiply by `~u64(0)`; elsewhere it uses the 6-step shift-and-XOR cascade.

#### Whole-Slice Scans and Whitespace

- **`index_byte` / `last_index_byte`:** Scan 64-byte blocks, then 16-byte chunks, then a page-safe masked `head16` load (scalar fallback only at page boundaries or under sanitizers). On x86-64, slices `< 64` bytes stay inline on `.V2`.
- **`index_bytes(haystack, needle)`:** Delegates 1-byte needles to `index_byte`. Multi-byte needles dispatch via `scan_bytes` to `index_bytes_loop`, matching the first and last bytes simultaneously across 64-byte `Block`s (`eq` + `pack`), then 16-byte chunks, then a scalar tail; candidates verify interior bytes with 8-byte `load8` comparisons (`bytes_equal`). On x86-64, inputs with `< 64` probe positions (`len(haystack) - (len(needle) - 1) < 64`) stay inline on the `.V2` floor (`BULK = false`, skipping the 64-byte loop); longer spans dispatch to `.V3` AVX2 (`index_bytes_v3`) or `.V2` (`index_bytes_v2`).
- **`count_byte` / `count_chars`:** Accumulate per-lane `0x00`/`0xFF` masks (subtracting adds 1) in 8-bit SIMD lanes for up to 255 blocks before widening and summing (reduced per vector on x86-64 so LLVM emits `psadbw`/`vpsadbw`). `count_chars` identifies UTF-8 continuation bytes (`0x80..0xBF`) in one signed compare: `i8(b) < -64`.
- **`skip_ws`, `is_ws`, `is_markup_ws`:** `is_ws` tests `' '`, `'\t'`, `'\n'`, `'\r'`; `is_markup_ws` adds `'\f'`. `skip_ws` checks up to 4 bytes scalar first, then switches to 64-byte blocks. Because the four ASCII whitespace bytes have distinct low nibbles (`0, 9, 10, 13`), one 16-byte lookup (`WS_BY_LOW`) XORed with the input produces `0` solely for whitespace. On x86-64, `pshufb` ignores bits 4–6 and zeroes bytes `>= 0x80`, saving the `b & 0x0F` mask.

#### ASCII Prefix and UTF-8 Validation

- **Inline ASCII scans:** `ascii_prefix(b)` loops 16 bytes (`is_ascii16`) when `!NO_SIMD`, then 8 bytes (`load8 & 0x8080...`), then single bytes. `is_ascii_slice(b)` checks `ascii_prefix(b) == len(b)`.
- **Whole-slice validation:** `utf8_valid_fast(b)` scans `ascii_prefix(b)` inline and returns `(ascii = true, ok = true)` without a call on pure ASCII. On the first non-ASCII byte at `i`, it calls `@(cold) #force_no_inline utf8_valid_cold(b[i:])`, dispatching `utf8_blocks` on the active tier. `utf8_valid(text)` returns `utf8_valid_fast`'s `ok`.
- **Keiser-Lemire 3-table engine (`utf8_next`, `utf8_stop`, `utf8_blocks`, `utf8_window`):** Evaluates `BEFORE_HIGH`, `BEFORE_LOW`, and `OWN_HIGH` over each tier's native vector width:
  - **Streaming ASCII skip:** An all-ASCII 64-byte block skips all table lookups; following another ASCII block it does zero work, and following a non-ASCII block it checks only `open_sequence` to catch truncated sequences across the boundary.
  - **Branchless error accumulation:** Errors OR into `Utf8_State.err` without branching in the loop and are tested via `utf8_clean`, `utf8_ok` (checks `open_sequence` at EOF), or `utf8_stop` (validates `0..=last`, requiring ASCII at `b[last]`).
  - **192-byte `Utf8_State`:** `prev`, `err`, and `lead` are stored as 64-byte vectors because narrower state prevents LLVM from folding 32-byte lane rotations on `.V3`.
  - **Overlapping loads vs. rotations:** In `utf8_blocks`, 16-byte tiers read bytes 1–3 positions earlier via unaligned overlapping loads; `.V3` uses in-register rotations (`before`) because LLVM splits overlapping 32-byte loads through GPRs.

#### Lane Compaction (`compress`)

`compress(b, keep, out)` packs bytes selected by `keep` contiguously into `out` and returns their count (used by dense JSON writing to strip whitespace in one pass):

- One vector `count_ones` counts kept bytes in each of the eight 8-byte chunks; multiplying those packed counts by `0x0101_0101_0101_0101` (shifted left 8 bits) computes all eight output offsets in one scalar multiply.
- A 2 KiB read-only table (`KEEP_LANES[256]`) maps each 8-bit mask to shuffle indices; adding `HI_OFFSET` in vector registers avoids a GPR-to-NEON transfer on ARM64, and `lookup` gathers 16 lanes before writing two overlapping 8-byte stores per register.
- **Caller contract:** Because the SIMD path always issues eight unconditional 8-byte stores (even when `keep == 0`), `out` must be non-nil with at least 64 writable bytes.

#### Page-Safe Over-Reads, Loads, and Short Copies

- **`over_read(p, size)` (file-private):** Checks `p != nil && (uintptr(p) & 4095) <= 4096 - size`. A load starting at a readable byte that does not cross a 4 KiB page boundary cannot fault. Under sanitizers (`ODIN_SANITIZER_FLAGS != {}`), `over_read` always returns `false` so ASan never observes out-of-slice reads.
- **`head16`, `live16`, `load_padded`, `load_block`:** Use `over_read` for a single masked vector load (`LIVE_LANES[64 - n:]`) whenever safe, falling back to a stack copy into a zeroed 64-byte buffer only in the last 15/63 bytes of a page or under sanitizers. `load_block` dispatches between `load` and `load_padded` through one 64-lane vector to avoid register spills on x86-64 and Wasm. Raw unaligned helpers (`load`, `load16`, `load8`, `store16`) require caller-guaranteed bounds.
- **`copy_short(dst, src, n)`:** Copies non-overlapping bytes without `memcpy` overhead — `intrinsics.mem_copy_non_overlapping` for `n > 32`, two overlapping 16-byte vector pairs (or four overlapping `u64`s under `NO_SIMD`) for `16..=32`, two overlapping `u64`/`u32` pairs for `4..16`, and a scalar loop for `< 4`.

---

## Scalar and Text Spelling (`lib/base/spell`)

`lib/base/spell` provides decimal number parsing and formatting, layered UTF-8 validation and single-character scanning, JSON escape decoding, HTML5 named entity lookup, RFC 3339 date/time parsing and UTC formatting, and standard RFC 4648 base64 sizing, encoding, and validation.

**Portability and embedded tables:** No procedure allocates; the cold multi-precision float fallbacks (`long_number` and `wide_double`) bind `context = runtime.default_context()` solely to invoke non-allocating `core:strconv.parse_f64`. Hardware SIMD usage either delegates to `kernel` or is gated on `ODIN_ENDIAN == .Little && !kernel.NO_SIMD` (`sixteen_digits` in `zmij.odin`, falling back to two scalar `bcd8` calls under `NO_SIMD`). Two read-only `#load` table sets live in `rodata` with no runtime initialization: `zmij/{pow10_sig,exp_shift}.bin` (generated by `tools/generators/zmij_tables.py`) and `entities/{nodes,terminals,offsets,text}.bin` (generated from WHATWG `entities.json` by `tools/generators/html_entities.py`).

### Number Parsing Ladder

Decimal parsers return a 16-byte `Number` (`#assert(size_of(Number) == 16)`):

```odin
Number :: struct {
	bits: u64,
	kind: Number_Kind, // .Int (i64, -0 -> 0), .Uint (u64 > max(i64)), .Float (IEEE 754 f64, preserves -0.0), .Wide
}
```

Decimal parsers never produce `NaN` or `Inf` in a `Number`: tokens like `NaN`/`Infinity` fail syntax (`ok == false`), and overflowing finite decimals or inputs exceeding `MAX_NUMBER_DIGITS` (4096) with unsettled order return `{0, .Wide}`.

**Entry points by pre-validation level:**

- **Full-span:** `number_strict` (RFC 8259: tries `number_short` first, then `lex_decimal`) and `number_loose` (JSON5: allows leading `+`, `.5`, `5.`, still rejects `01` and bare `.`).
- **Walk-counted fast paths:** `number_int` (1–19 digit signed integer via `fold_digits_end`), `number_fraction` (uses `fold_digits_end_words` + Clinger/Eisel-Lemire when both halves are `1..=19`, total `<= 19`, and `hi >= FOLD_WORDS_FROM + 19` = 43), and `number_exponent` (folds up to 19 significand digits into `number_significand`, falling back to `number_decimal`).
- **Loop-free SWAR short-span parsers (`number_short.odin`):**
  - `number_short`: 1–16 byte exponent-free RFC 8259 spans after optional `-` using 1–2 `kernel.load8` loads (requires 8 readable bytes from first digit for `m <= 8`, or 16 for `9..=16`); pads trailing bytes to `'0'` and splices a single `.` across words so `<= 15` digits yield one exact binary64 division.
  - `integer_short`: 1–16 digit RFC 8259 integers when `max(p + 8, hi) <= len(src)`, validating digits in parallel via `((x + 0x06...) | x) & 0xF0... == 0` on `w ~ 0x30...`.
  - `float_short`: exponent-free RFC 8259 numbers with `<= 7` integer digits (8 without `.`), `<= 8` fraction digits, `<= 15` total, and 16 readable bytes from the first digit; locates `.` branchlessly via SWAR zero-byte detection on `w ~ 0x2E...` and runs one exact Clinger division.

**SWAR digit folding (`digits.odin`):** `non_digit_bytes(w)` marks non-digits via `((w - 0x30...) | (w + 0x46...)) & 0x80...`. `digits8_value` folds 8 ASCII digits into a `u64` in three parallel multiplies (`* 2561 >> 8`, `* (1 + 100 << 16) >> 16`, `* 10000 + hi`). `digit_fold` advances in 8-byte steps and keeps `Number_Lex.mant` exact up to `FOLDED_DIGITS = 19`. `fold_digits_end` uses 1–3 masked 8-byte loads (`KEEP_DIGITS[0..8]`) when `end >= FOLD_WORDS_FROM` (24), and a short scalar loop below 24 bytes to stay strictly in bounds.

**Value resolution tiers:**

1. **Exact integers (`!has_frac && !has_exp`):** Up to 19 digits sit in `mant`; a non-negative 20-digit value checks `overflow_mul(mant, 10)` and `overflow_add`. Returns `.Int` for `[-2^63, 2^63 - 1]` (`-0` -> `0`) or `.Uint` for `[2^63, 2^64 - 1]`; larger integers fall through to float.
2. **Clinger (`digits <= 19`):** When `mant <= 2^53` and `-22 <= e <= 22`, one binary64 multiply or divide by `POW10_F64[|e|]` is exact; `23 <= e <= 37` shifts excess powers into `f64(mant)` first if the product stays `<= 1e15`.
3. **Eisel-Lemire (`digits <= 19`):** Calls `strconv.fast_float_compute_float` with `e` clamped to `±1000` (`SCALE_CLAMP`); `F64_INF_BITS` becomes `{0, .Wide}`, otherwise the sign bit is ORed in as `.Float`.
4. **Long decimals (`> 19` digits, `long_number`):** Exponents saturate at `i64(max(i32)) + 1`. `decimal_order` computes the decimal order (`value in [10^(order - 1), 10^order)`): zero or `order <= -324` returns signed `±0.0`; `order >= 310` or total digits `> 4096` returns `{0, .Wide}`; otherwise `strconv.parse_f64` rounds exactly (mapping overflow to `.Wide`).
5. **`.Wide` to `f64` (`wide_double`):** Returns signed `±0.0` for `order <= -324` and `±Inf` for `order >= 310`. For finite orders past 4096 digits or near binary64 midpoints, compacts up to `SIG_MAX = 768` significant digits plus a sticky `'1'` (if any dropped digit is nonzero) into a `[768 + 32]u8` stack buffer and runs `strconv.parse_f64`.

Helpers `decimal_parts(s)` (strips leading zeros, normalizes `-0` to `(false, "0")`) and `is_plain_int_dec(s)` inspect decimal text without full parsing.

### Integer and Shortest Round-Trip Float Formatting (`zmij.odin`)

- **Integers (`put_u64`, `put_i64`):** Callers must supply **at least 24 writable bytes** at `dst` because unaligned 8- and 16-byte stores write past the exact digit count. `put_u64` partitions at `10^8` and `10^16`: `< 10^8` uses `lead8_text` (`bcd8` + `ctz >> 3`, one 8-byte store); `< 10^16` pairs `lead8_text` with `bcd8 | ZEROS8`; `>= 10^16` formats the trailing 16 digits with SIMD `sixteen_digits` (`#simd[16]u8`, using SSE2 `pmulhuw` on `amd64`) when `!kernel.NO_SIMD`, or two scalar `bcd8` stores under `NO_SIMD`. `put_i64` stores `'-'` unconditionally at `dst[0]`, advances by `int(v < 0)`, and formats `0 - u64(v)` so `min(i64)` needs no branch.
- **Floats (Zmij algorithm):** Backed by `zmij/pow10_sig.bin` (128-bit significands for `-342 <= k <= 341`) and `zmij/exp_shift.bin`. `f64_digits` handles regular values (192×64→128-bit `zmij_umul192_hi128`), power-of-two boundaries (`zmij_to_decimal_irregular`), subnormals (`zmij_subnormal_decimal`), and `±0.0`, formatting digits via `sixteen_digits` (or two `bcd8` stores under `NO_SIMD`) and trimming trailing zeros with `clz`. `f32_digits` uses a 64-bit multiply path and `bcd8` for up to 9 digits. Two front ends format those `(k, n)` digits (`10^(n-1) <= |f| < 10^n`):
  - **`put_f64` / `put_f32`:** Requires `>= 32` bytes (`[^]u8`), plain decimal window `-3 <= n <= 6` (`[1e-4, 1e6)`), appends `.0` to whole floats, returns `(0, false)` for `NaN`/`±Inf`.
  - **`float64_text`:** Requires `len(buf) >= 35` (`[]u8`), jq plain decimal window `n >= -3 && n <= k + 15`, appends `.0` to whole floats, returns `("", true)` for `NaN`/`±Inf`.
  - Outside the plain window, both emit `d[.ddd]e±dd[d]` with an explicit sign and at least two exponent digits. Appending `.0` preserves `-0.0` and keeps floats distinct from integers.

### Text Validation, JSON Escapes, and HTML5 Entities

- **Fault taxonomy (`Fault_Kind`):** Shared `enum u8` (`.None`, `.Truncated`, `.Bad_Char`, `.Bad_Escape`, `.Bad_Number`, `.Too_Wide`, `.Bad_Width`, `.Duplicate_Key`, `.Refused`); budget and allocation failures are excluded.
- **Layered UTF-8 validation:** Inline `ascii_16(src, q, n)` covers spans up to `ASCII_RUN_MAX` (128 bytes) using one masked 16-byte load (`n <= 16` with `q + 16 <= len(src)`) or ORed overlapping 16-byte loads (`17..=128`). On any non-ASCII or short tail, `text_fault` falls into `#force_no_inline text_scan`, which runs `kernel.utf8_valid` first and only walks byte-by-byte with strict RFC 3629 `utf8_scan_one` (rejecting `< 0xC2`, `> 0xF4`, overlongs, surrogates, `> U+10FFFF`) on failure. Single-character helpers expose `utf8_char`, `utf8_subpart` (Unicode maximal ill-formed subpart), and `utf8_lax` (copies a valid sequence or writes `REPLACEMENT` `U+FFFD` into a 4-byte `out`), alongside navigation/run helpers (`bom_length`, `is_continuation`, `lead_width`, `char_start`, `skip_continuations`, SWAR `digit_end`, `hex_digit_end`).
- **JSON escapes (`escape.odin`):** `ESCAPED: [256]u8` maps the 8 single-letter escapes; `HEX_NIBBLE: [256]u8` validates `hex4` via `(a | b | c | d) & 0xF0 == 0` and branchless `u32be` SWAR `hex4_value` decodes already-validated hex. `string_escape(e, room)` returns `(r, 2)` for single-letter escapes, `(r, 6)` for BMP `\uXXXX` outside `0xD800..0xDFFF`, `(r, 12)` for valid UTF-16 surrogate pairs, and `(0, 0)` on truncation, unknown escapes, bad hex, or lone/unpaired surrogates. `high_surrogate`, `low_surrogate`, and `surrogate_pair` are exported for formats sharing surrogate logic. Raw unescaped control bytes (`< 0x20`) are rejected by format walks while escaped forms decode cleanly.
- **HTML5 named entity trie (`entities.odin`):** Embeds all 2,231 WHATWG named character references in 9,854 `u32le` nodes (`ch (7 bits) | count (6 bits) << 7 | first (19 bits) << 13`), with children sorted by ASCII byte for binary search (`entity_child`). `ENTITY_TERMINALS[i]` (`u16le`) stores `0` or `1 + value_index` into `ENTITY_OFFSETS`/`ENTITY_TEXT`. `entity_prefix(p, end)` matches the longest valid reference past `&` (including WHATWG legacy semicolon-less references); `entity_named(name)` matches an exact `name;` reference (caller omits `;`).

### RFC 3339 Dates/Times and RFC 4648 Base64

- **Dates and times (`date.odin`):** `is_date_time` (`T`/`t` separator only), `is_full_date` (leap-year aware), and `is_full_time` enforce strict RFC 3339, accepting leap second `60` only when the UTC minute is `23:59` (`h * 60 + mi - offset` equals `1439` or `-1`). `date_time_utc(text, optional_seconds := false)` converts years `0000..=9999` using Howard Hinnant's `days_from_civil` (shifted `+400` years for unsigned division), accepts `' '` as separator, permits omitted `:SS` when `optional_seconds` is true (TOML 1.1; fractions disallowed without seconds), truncates past 9 fractional digits, and maps leap second `60` to the start of the next second. `date_time_nsec` converts to UTC nanoseconds since Unix epoch, distinguishing bad syntax/calendar (`spelled == false`) from `i64` overflow (`in_range == false`, outside `1677-09-21T00:12:43.145224192Z`..`2262-04-11T23:47:16.854775807Z`). For formatting, `put_rfc3339_utc_sec(dst, sec, frac = 0)` formats UTC seconds (`0000..=9999`) and sub-second nanoseconds (`0..=999_999_999`) via Howard Hinnant's `civil_from_days0` into `YYYY-MM-DDTHH:MM:SS[.frac]Z` (omitting `.frac` when zero, trimming trailing fractional zeros, requiring `len(dst) >= 30`); `put_rfc3339_utc(dst, nsec)` splits signed Unix nanoseconds (`time.Time._nsec`) with floored seconds and delegates to `put_rfc3339_utc_sec`.
- **Base64 (`base64.odin`):** Standard RFC 4648 only (`A-Z`, `a-z`, `0-9`, `+`, `/`, `'='`; no URL-safe alphabet, no decoder). `base64_room(n)` computes `((n + 2) / 3) * 4` with overflow check (`u64(n) > u64((max(int) / 4) * 3)`). `base64_encode_group(dst, a, b, c)` writes 4 bytes (caller guarantees `>= 4` writable bytes), `base64_encode_tail(dst, src, k)` encodes `1 <= k <= 3` trailing bytes via `base64_encode_group` and pads unused positions with `'='`, and `base64_encode(dst, src)` encodes non-overlapping slices using both. `base64_valid(b)` skips ASCII whitespace (`' '`, `'\t'`, `'\n'`, `'\r'`), requires complete 4-character quanta, allows at most two `'='` pads only in positions 2 and 3 of the final quantum, and rejects any non-whitespace data byte after `'='`.

---

## Verification

Changes to Layer 0 primitives should be verified across:

- **Multiple optimization levels (`-o:none`, `-o:minimal`, `-o:speed`):** `-o:none` catches ABI mismatches when `#force_inline` helpers are not inlined; `-o:speed` catches over-read and LLVM codegen regressions.
- **x86-64 tier isolation and detection:** Disassembly checks confirm zero VEX (`v*`) instructions leak into `.V2`/floor symbols while `.V3` loops remain present and inlined; `-define:TIER=0`, `-define:TIER=1`, and auto-detect tests cover both forced tiers and thread-safe runtime CPUID/`xgetbv(0)` caching.
- **Virtual guard pages:** Inputs placed immediately before an unmapped page (`virtual.protect(..., {})`) verify `head16`, `load_padded`, and every scan never fault at page boundaries.
- **Cross-target strict checks:** `darwin_arm64`, `linux_arm64`, `linux_amd64`, `windows_amd64`, `linux_riscv64`, `freestanding_amd64_sysv`, `freestanding_wasm32` (with and without `simd128`), and `wasi_wasm32`.
- **Unit suites (`lib/base/kernel/test/`, `lib/base/spell/test/`):** Cover boundary/midpoint number round-trips, SWAR short-span parity with `number_strict`, `wide_double` overlong decimals, Zmij subnormals and whole floats, RFC 3629 UTF-8 and maximal subparts, JSON escapes and lone surrogates, HTML5 entity trie lookups, RFC 3339 leap seconds and nanosecond bounds, and RFC 4648 base64 overflow, padding, and whitespace rules.
