# Layer 0 Primitives (`lib/base/kernel`, `lib/base/spell`)

`lib/base/kernel` and `lib/base/spell` form stury's freestanding Layer 0 base. Both are format-neutral, allocate nothing, import no OS packages, mark public procedures `"contextless"`, hold no mutable globals (except `kernel`'s read-once CPUID cache), and require little-endian targets (enforced at compile time with `#panic`).

## 1. SIMD Kernels (`lib/base/kernel`)

`kernel` turns 64-byte chunks into 64-bit bitmasks (`u64`) and provides bulk byte scans, counting, whitespace skipping, UTF-8 validation, byte-set matching, and lane compaction.

### 64-Byte `Block`, Tiers, and `NO_SIMD`

Format walks stay 16-byte SIMD everywhere so they run on x86-64-v2 without register-width transitions or duplicated parsers. Long linear bulk loops (string scans, byte searches, counts, UTF-8, regex prefiltering, CSV framing) dispatch to 32-byte AVX2+PCLMULQDQ (`.V3`) when the CPU supports it.

`Block` is `[4]#simd[16]u8`. Passing four 16-byte vectors guarantees identical ABI register layout across procedures with different x86 target features, even at `-o:none`. Inside kernels, `Block` transmutes to `#simd[64]u8` on x86-64, `[4]#simd[16]u8` on ARM64 and Wasm, or `[64 / VECTOR_BYTES[T]]#simd[VECTOR_BYTES[T]]u8` inside `$T`-parameterized loops.

| Target | Tiers | Width | Features |
|---|---|---|---|
| `amd64` | `.V2` (floor) / `.V3` | 16 B / 32 B | `ssse3,sse4.1,sse4.2,popcnt` / `avx,avx2,bmi,bmi2,popcnt,pclmul,-slow-unaligned-mem-32` |
| `arm64` | `.Base` | 16 B | NEON (+ `aes`/`pmull` on Darwin or `+aes`) |
| `wasm32` / `wasm64p32` | `.Base` | 16 B or scalar | `simd128` if enabled, else `NO_SIMD` |
| Other (`riscv64`, etc.) | `.Base` | scalar | `NO_SIMD` |

- **`NO_SIMD` fallback:** Active when `!(amd64 || arm64 || (IS_WASM && has_target_feature("simd128")))`. Switches scans and whitespace skipping to scalar byte loops, `ascii_prefix` to 8-byte `load8`, UTF-8 to scalar RFC 3629 (`utf8_valid_scalar`), `compress` to scalar `m &= m - 1` (omitting the 2 KiB `KEEP_LANES` table), `copy_short` to four overlapping `u64`s, and `lookup`/`is_ascii16`/`all_zero` to array indexing and `reduce_or`.
- **x86-64 runtime dispatch (`tier()`):** Reads a relaxed-atomic `cached_tier` (`0` = unprobed, otherwise `u8(tier) + 1`). The first call probes `CPUID` leaves 0, 1, and 7 (`PCLMUL`, `SSSE3..SSE4.2`, `POPCNT`, `XSAVE`, `OSXSAVE`, `AVX`, `BMI1/2`, `AVX2`) and `xgetbv(0) & 0x6 == 0x6`. `-define:TIER=0|1` pins `tier()` at compile time.
- **Tiered loop rules:** Wrap `#force_inline` `$T` loops in `#force_no_inline` `@(enable_target_feature = kernel.FEATURES[T])` `*_v2`/`*_v3` entry points, keeping `< 64` B inputs inline on `.V2`. Hardware shims (`lookup_v2/v3`, `clmul_prefix_xor`, `pmull_prefix_xor`) stay non-generic and omit `#force_inline` so Odin permits target-feature calls while LLVM inlines them at `-o:speed`. `-slow-unaligned-mem-32` keeps LLVM from splitting 32-byte loads on `.V3`.

### Core Kernels and Contracts

- **Mask packing (`pack`, `pack_n`, `first_lane16`, `last_lane16`):**
  - x86-64 uses `pmovmskb`/`vpmovmskb`. Wasm SIMD128 shifts four `i8x16.bitmask` results (`eq`/`below`/`has` work per 16 B to fold into `bitmask` and `ptest`).
  - ARM64 NEON weights lanes by `{1..128}` via `simd.min` (avoiding `bit_and`, which breaks `cmtst`) and runs three rounds of opaque `llvm.aarch64.neon.addp.v16i8`. `pack_n` (2 to 4 masks) shares the third `addp` round across pairs. `first_lane16` and `last_lane16` narrow `0x00`/`0xFF` masks via `shrn` to 4 bits per lane (`ctz >> 2` and `(63 - clz) >> 2`; `0x80`-only masks are invalid).
  - Whole-vector tests (`is_ascii`, `any_lane`, `all_zero`) map to `reduce_max` on NEON, `v128.any_true` on Wasm, and `ptest` on x86-64.
- **Classification (`Nibble_Table`, `Byte_Set`, `control_or_high16`):** `classes` runs two 16-byte shuffles plus `AND` (`lo[b&15] & hi[b>>4]`). `Byte_Set` (48 B) compiles runtime `[4]u64` bitmaps into a 2-lookup layout (`<= 8` non-empty high-nibble rows) or an exact 3-lookup layout. `control_or_high16(v, $del)` tests `< 0x20`, `>= 0x80` (and `0x7F`) in one signed compare (`i8(v) < 0x20` or `i8(v+1) < 0x21`).
- **Escapes and quote parity:** `escaped(escape, &odd)` finds odd-run-escaped bytes in O(1) via borrow propagation (`((candidates << 1) | 0xAAAA...) - candidates`, carrying into `odd^` in `{0, 1}`). `prefix_xor` uses `pclmulqdq` (`.V3`), `vmull_p64` (ARM64 Darwin or `+aes`), or a 6-step shift-XOR.
- **Scans and whitespace:** `index_byte` and `last_index_byte` step through 64 B, 16 B, and page-safe `head16`. `index_bytes` matches first and last bytes across 64 B/16 B and verifies interiors with `load8` (`< 64` probe positions stay inline `.V2`). `count_byte` and `count_chars` accumulate 255 blocks in 8-bit lanes before widening (`psadbw` on x86-64; UTF-8 continuations are `i8(b) < -64`). `skip_ws` checks 4 scalar bytes, then `WS_BY_LOW[b & 15] ^ b == 0` in 64-byte blocks.
- **ASCII and UTF-8:** `ascii_prefix` steps 16 B -> 8 B -> 1 B. `utf8_valid_fast` returns inline on pure ASCII and calls cold `utf8_blocks` (Keiser-Lemire 3-table engine) at the first non-ASCII byte. All-ASCII 64 B blocks skip table lookups, checking only `open_sequence` after non-ASCII. `Utf8_State` (192 B) uses 64-byte vectors so `.V3` folds 32-byte in-register rotations (`before`), while 16-byte tiers use overlapping unaligned loads.
- **Compaction (`compress`):** Vector `count_ones` multiplied by `0x0101... << 8` computes all 8 chunk offsets in one multiply. The 2 KiB `KEEP_LANES[256]` table gathers 16 lanes and issues 8 unconditional 8-byte stores, so callers must pass a non-nil `out` with at least 64 writable bytes.
- **Page-safe over-reads and short copies:** `over_read(p, size)` permits unaligned vector loads when `(uintptr(p) & 4095) <= 4096 - size` (always `false` under `ODIN_SANITIZER_FLAGS`). `copy_short` picks `mem_copy_non_overlapping` (`> 32`), overlapping 16 B (`16..=32`), overlapping `u64`/`u32` (`4..16`), or scalar (`< 4`).

## 2. Scalar and Text Spelling (`lib/base/spell`)

`spell` provides zero-alloc number parsing and formatting, Mersenne numeric hashing, UTF-8 validation, JSON escapes, HTML5 entities, RFC 3339 dates and times, RFC 4648 base64, RFC 6901 JSON pointers, and shared decimal/columnar helpers. Cold multi-precision float fallbacks (`long_number`, `wide_double`) bind `runtime.default_context()` solely for non-allocating `strconv.parse_f64`. Embedded rodata tables live under `zmij/` (`pow10_sig.bin`, `exp_shift.bin`) and `entities/` (`nodes.bin`, `offsets.bin`, `root.bin`, `terminals.bin`, `text.bin`).

### Number Parsing Ladder (`number.odin`, `number_short.odin`, `digits.odin`)

Parsers return a 16-byte `Number{bits: u64, kind: Number_Kind}`: `.Int` (`i64`, with `-0` folded to `0`), `.Uint` (`u64 > max(i64)`), `.Float` (`f64`, preserving `-0.0`), or `.Wide` (overflow or `> MAX_NUMBER_DIGITS` = 4096). `NaN` and `Inf` fail syntax (`ok == false`).

Entry points cover strict RFC 8259 (`number_strict`: `number_short` -> `lex_decimal`), loose JSON5 (`number_loose`: `+`, `.5`, `5.`), walk-counted `number_int`/`number_fraction`/`number_exponent`, and loop-free SWAR fast paths: `number_short` (1 to 16 B, needing 8 or 16 readable bytes), `integer_short` (1 to 16 digits, `max(p+8, hi) <= len(src)`), and `float_short` (`<= 7` int digits, `<= 8` frac digits, `<= 15` total, 16 readable bytes).

In `digits.odin`, `digits8_value` folds 8 ASCII digits in 3 multiplies (`* 2561 >> 8`, `* (1 + 100<<16) >> 16`, `* 10000 + hi`), and `fold_digits_end` uses masked `load8` when `end >= FOLD_WORDS_FROM` (24), else scalar.

Resolution tiers run in order:

1. Exact integers (`<= 19` digits, or non-negative 20-digit overflow check) -> `.Int`/`.Uint`.
2. Clinger (`digits <= 19`, `mant <= 2^53`, `-22 <= e <= 22`, or `23..=37` shifted when `<= 1e15`).
3. Eisel-Lemire (`strconv.fast_float_compute_float`, `e` clamped to `±1000`; overflow to `.Wide`).
4. `long_number` (`> 19` digits): `decimal_order <= -324` -> `±0.0`; `>= 310` or `> 4096` digits -> `.Wide`; otherwise `strconv.parse_f64`.
5. `wide_double`: compacts up to `SIG_MAX = 768` significant digits plus a sticky `'1'` on the stack for `strconv.parse_f64`.

### Formatting, Hashing, Text, Escapes, Entities, Dates, Base64, Pointers

- **Integers and Zmij floats (`zmij.odin`):** `put_u64` and `put_i64` require at least 24 writable bytes (`lead8_text`, `bcd8`, and 16-digit SIMD `sixteen_digits` or two scalar `bcd8` under `NO_SIMD`; `put_i64` stores `'-'` unconditionally and formats `0 - u64(v)`). `f64_digits` (192x64 -> 128-bit `zmij_umul192_hi128` plus irregular and subnormal paths) and `f32_digits` feed `put_f64`/`put_f32` (`>= 32` B, plain window `-3 <= n <= 6`, returns `false` on non-finite) and `float64_text` (`>= 35` B, jq window `n >= -3 && n <= k + 15`). Both append `.0` to whole floats.
- **Canonical number hashing (`number_hash.odin`):** Two-fold Mersenne reduction `residue` mod `RESIDUE_MOD = (1 << 61) - 1` (`v < 2^122 - 2^61`) plus `mix64`, so doubles, big ints, and decimal strings of equal numerical value hash identically.
- **UTF-8 and escapes (`text.odin`, `escape.odin`):** `ascii_16` handles `<= 128` B inline; `text_fault` delegates to cold `text_scan` (`kernel.utf8_valid` then strict RFC 3629 `utf8_scan_one`), alongside `utf8_subpart`, `utf8_lax` (`U+FFFD`), and `Fault_Kind`. `string_escape` decodes single-letter (2 B), BMP `\uXXXX` (6 B), and UTF-16 surrogate pairs (12 B) via `ESCAPED`/`HEX_NIBBLE` and branchless `u32be` `hex4_value`.
- **HTML5 entities (`entities.odin`):** 2,231 WHATWG references in 9,854 sorted `u32le` trie nodes (`ch:7 | count:6 | first:19`), supporting longest-prefix `entity_prefix` (legacy semicolon-less) and exact `entity_named`.
- **RFC 3339 (`date.odin`):** Strict `is_date_time`, `is_full_date`, and `is_full_time` (leap second `60` only at UTC `23:59`). `date_time_utc` covers years `0000..=9999` (Hinnant `days_from_civil`, optional `:SS` for TOML 1.1), and `date_time_nsec` separates syntax errors from `i64` range (`1677..2262`). `put_rfc3339_utc` and `put_rfc3339_utc_sec` format UTC timestamps (`>= 30` B).
- **Base64, JSON Pointer, decimals, columnar (`base64.odin`, `pointer.odin`, `decimal.odin`, `columnar.odin`):** Standard RFC 4648 base64 (`base64_room`, `base64_encode_group`, `base64_encode_tail`, `base64_encode`, `base64_valid`, whitespace-skipping, `<= 2` trailing `=`). `pointer.odin` splits and unescapes (`~1` -> `/`, `~0` -> `~`) RFC 6901 pointers, borrowing unescaped tokens. `decimal.odin` and `columnar.odin` hold shared fixed-scale decimal and columnar formatting helpers used by Arrow and Parquet.

## Key Files and Verification

- **`lib/base/kernel/`:** `kernel.odin`, `block_arm64.odin`, `block_lanes64.odin`, `tier_amd64.odin`, `tier_single.odin`, `scan.odin`, `utf8.odin`, `byte_set.odin`, `compress.odin`.
- **`lib/base/spell/`:** `number.odin`, `number_short.odin`, `number_hash.odin`, `digits.odin`, `zmij.odin`, `text.odin`, `escape.odin`, `entities.odin`, `date.odin`, `base64.odin`, `pointer.odin`, `decimal.odin`, `columnar.odin`, plus `lib/base/spell/zmij/pow10_sig.bin`, `lib/base/spell/zmij/exp_shift.bin`, and `lib/base/spell/entities/nodes.bin`, `lib/base/spell/entities/offsets.bin`, `lib/base/spell/entities/root.bin`, `lib/base/spell/entities/terminals.bin`, `lib/base/spell/entities/text.bin`.
- **Verification (`lib/base/{kernel,spell}/test/`):** Tested at `-o:none`, `-o:minimal`, and `-o:speed`, with x86 `.V2`/`.V3` disassembly checks for zero VEX leakage, virtual guard-page boundary tests (`virtual.protect`), and cross-target builds (`darwin_arm64`, `linux_{arm64,amd64,riscv64}`, `windows_amd64`, `freestanding_{amd64_sysv,wasm32}`, `wasi_wasm32`).
