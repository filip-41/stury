# Layer 0 Primitives (`lib/base/kernel`, `lib/base/spell`)

`kernel` and `spell` are stury's freestanding base layer. They are format-neutral, import no OS packages, require little-endian targets (checked with `#panic`), and keep no mutable globals other than `kernel`'s one-time CPUID tier cache.

Almost all public procedures are `"contextless"` and do not allocate. The two exceptions are `spell.pointer_split` and `spell.normalize_decimal_text`, which take an explicit `runtime.Allocator`. Cold float fallbacks (`long_number`, `wide_double`) bind `runtime.default_context()` only to call non-allocating `strconv.parse_f64`.

## 1. SIMD Kernels (`lib/base/kernel`)

`kernel` turns 64-byte chunks into 64-bit bitmasks and provides bulk scans, counts, whitespace skipping, UTF-8 validation, byte-set matching, and lane compaction.

### Tiers, `Block`, and `NO_SIMD`

| Target | Tiers | Width | Features |
|---|---|---|---|
| `amd64` | `.V2` (floor) / `.V3` | 16 B / 32 B | `ssse3,sse4.1,sse4.2,popcnt` / `avx,avx2,bmi,bmi2,popcnt,pclmul,-slow-unaligned-mem-32` |
| `arm64` | `.Base` | 16 B | NEON (`+aes`/`pmull` on Darwin or when enabled) |
| `wasm32` / `wasm64p32` | `.Base` | 16 B or scalar | `simd128` when enabled, else `NO_SIMD` |
| Other (`riscv64`, etc.) | `.Base` | scalar | `NO_SIMD` |

- **`Block` (`[4]#simd[16]u8`):** Passing four 16-byte vectors keeps the ABI identical across x86 procedures compiled with different target features, even at `-o:none`. Kernels transmute `Block` to wider or per-tier vectors internally.
- **Runtime dispatch (`tier()`):** Probes CPUID + `xgetbv` once into an atomic cache on x86-64. Pass `-define:TIER=0` or `1` to pin a tier at compile time. Bulk loops and tiered walks (JSON, DSV) dispatch to `.V3` on AVX2 CPUs while keeping short inputs (`< 64` B) inline on `.V2`.
- **Tiered entry points:** `#force_inline` `$T` loops are wrapped in `#force_no_inline` `@(enable_target_feature = FEATURES[T])` wrappers (`*_v2`/`*_v3`) so VEX instructions never leak into `.V2` code.
- **`NO_SIMD` fallback:** Targets without SIMD compile scalar byte/word implementations and omit SIMD lookup tables (such as `KEEP_LANES`).

### Building Blocks

- **Masks and vector tests (`block_*.odin`):** `pack` and `pack_n` turn 64-byte lane comparisons into `u64` masks (`pmovmskb` on x86, weighted `addp` on NEON, `i8x16.bitmask` on Wasm). `first_lane16`/`last_lane16` find matching lanes in a 16-byte vector. `is_ascii`, `any_lane`, and `all_zero` test whole vectors without building a bitmask.
- **Classification (`kernel.odin`, `byte_set.odin`):** `Nibble_Table` classifies 64 bytes with two shuffles and an `AND`. `Byte_Set` matches arbitrary byte sets: a 2/3-lookup SIMD table on x86/Wasm, and a 256-bit bitmap on ARM64 and `NO_SIMD`. `control_or_high(v, $del)` flags control bytes, non-ASCII, and optionally `0x7F` in one signed compare.
- **Escapes and parity (`kernel.odin`):** `escaped` locates backslash-escaped bytes in O(1) via borrow propagation; `prefix_xor` computes quote-parity masks using `pclmulqdq`, `vmull_p64`, or shift-XOR.
- **Scans and whitespace (`scan.odin`):** `index_byte`, `last_index_byte`, `index_bytes`, `count_byte`, `count_chars`, and `skip_ws` / `skip_ws_tier` (which uses NEON `lookup32` on ARM64). `over_read(p, size)` guards unaligned vector loads against crossing a 4 KiB page boundary (disabled under sanitizers). `copy_short` handles small copies without calling `memcpy`.
- **ASCII and UTF-8 (`utf8.odin`):** `ascii_prefix` steps 64 -> 16 -> 8 -> 1 B. `utf8_valid` returns `(ok, ascii)` (`#optional_ok`) inline for pure ASCII and jumps to cold Keiser-Lemire block validation (`utf8_valid_cold`) at the first non-ASCII byte. `utf8_step` validates one non-ASCII sequence and returns the end of its maximal subpart (`Utf8_Step`: `.Ok`, `.Truncated`, `.Ill`).
- **Compaction (`compress.odin`):** Packs lanes selected by a 64-bit mask using a 2 KiB `KEEP_LANES` table and 8 unconditional 8-byte stores. Callers must provide a non-nil `out` with at least 64 writable bytes.

## 2. Scalar and Text Spelling (`lib/base/spell`)

### Number Parsing (`number.odin`, `number_short.odin`, `digits.odin`)

Parsers return a 16-byte `Number{bits: u64, kind: Number_Kind}`:
- `.Int`: exact `i64` (`-0` folds to `0`).
- `.Uint`: exact `u64 > max(i64)`.
- `.Float`: correctly rounded `f64` (keeps `-0.0` and signed underflow).
- `.Wide`: past `f64` range, or `> 4096` digits with a finite order.

Entry points cover RFC 8259 (`number_strict`), JSON5 (`number_loose`), walk-counted spans (`number_int`, `number_fraction`, `number_exponent`), and SWAR fast paths (`number_short`, `integer_short`, `float_short`) built on 8-byte digit folding (`digits.odin`).

Resolution runs from cheapest to slowest:
1. Exact integer (`<= 19` digits, or non-negative 20-digit `u64` check).
2. Clinger fast path (`mant <= 2^53`, `-22 <= e <= 22`, or `23..=37` shifted when `<= 1e15`).
3. Eisel-Lemire (`strconv.fast_float_compute_float`, overflow to `.Wide`).
4. `long_number` (`> 19` digits): settles clear underflow/overflow by `decimal_order`, else calls `strconv.parse_f64`.
5. `wide_double`: compacts up to 768 significant digits plus a sticky `'1'` on the stack for exact rounding of `.Wide` text.

### Number Formatting and Hashing (`zmij.odin`, `number_hash.odin`)

- **Integers and Zmij floats (`zmij.odin`):** `put_u64`/`put_i64` need `>= 24` writable bytes (`bcd8` and 16-digit SIMD `sixteen_digits`). `put_f64`/`put_f32` (`>= 32` B) emit shortest round-trip decimals (embedded `zmij/*.bin` tables), appending `.0` to whole floats and returning `false` on NaN/Inf. `format_f64_layout` and `float64_text` (`>= 35` B, jq layout) handle custom plain/exponent windows.
- **Canonical hashing (`number_hash.odin`):** `residue` reduces any `u128` mod `2^61 - 1`, paired with `mix64` so equal integers hash identically whether stored as doubles, big ints (`decimal_hash`), or `integral_double_hash`.

### Arbitrary-Exponent Decimals and Columnar Formatters (`decimal.odin`, `columnar.odin`)

- **`decimal.odin`:** Exact arbitrary-exponent `Decimal` values used by schema validation and rules: `valid_decimal_text`, `normalize_decimal_text` (validates before allocating; returns `.Ok`/`.Invalid`/`.Out_Of_Memory`), `decimal_parse` (`#optional_ok`), `decimal_compare`, `decimal_i64`/`decimal_u64`, `decimal_integral`, `decimal_multiple_of`, and `hash_decimal`.
- **`columnar.odin`:** Formatters shared by Arrow and Parquet: `format_date_days`, `format_time_of_day`, `format_timestamp` (`frac_digits` in `0..=9`), `format_decimal_i64`, and `format_decimal_bytes` (16/32 B little-endian for Arrow; 1..=32 B big-endian for Parquet).

### Text, Escapes, Entities, Dates, Base64, and Pointers

- **Text & UTF-8 (`text.odin`):** `ascii_16` (`<= 128` B inline ASCII check), `text_scan` (validates via `kernel.utf8_valid`, finds first bad byte on strict failure), `utf8_lax` (replaces maximal ill-formed subparts with `U+FFFD`), `bom_length`, `digit_end`, `hex_digit_end`, `is_continuation`, `lead_width`, `char_start`.
- **JSON escapes (`escape.odin`):** `ESCAPED`, `HEX_NIBBLE`, `hex4`, `hex4_value`, `string_escape` (single-letter, `\uXXXX`, and UTF-16 surrogate pairs), and `surrogate_pair`/`high_surrogate`/`low_surrogate`.
- **HTML5 entities (`entities.odin`):** Compact `u32le` trie (`entities/*.bin`) of all 2,231 WHATWG named character references; supports `entity_prefix` (longest match, including legacy semicolon-less forms) and exact `entity_named`.
- **Dates & timestamps (`date.odin`):** Strict RFC 3339 predicates (`is_date_time`, `is_full_date`, `is_full_time`), UTC parsing/formatting (`date_time_utc`, `date_time_nsec`, `put_rfc3339_utc`, `put_rfc3339_utc_sec`, `epoch_to_sec_nsec`, `epoch_to_nsec`, `days_from_civil_i64`, `civil_from_days_i64`), and `normalize_yaml_timestamp`.
- **Base64 (`base64.odin`):** Standard RFC 4648 `base64_room`, `base64_encode`, and whitespace-skipping `base64_valid`.
- **JSON Pointer (`pointer.odin`):** RFC 6901 `pointer_split` (borrows unescaped tokens, allocates unescaped storage only when needed), `pointer_destroy`, `token_escaped_len`, `token_escape`, and `array_index`.

## Layout and Verification

- **`lib/base/kernel/`:** `kernel.odin`, `block_arm64.odin`, `block_lanes64.odin`, `tier_amd64.odin`, `tier_single.odin`, `scan.odin`, `utf8.odin`, `byte_set.odin`, `compress.odin`.
- **`lib/base/spell/`:** `number.odin`, `number_short.odin`, `number_hash.odin`, `digits.odin`, `zmij.odin`, `decimal.odin`, `columnar.odin`, `text.odin`, `escape.odin`, `entities.odin`, `date.odin`, `base64.odin`, `pointer.odin`, plus embedded tables under `zmij/` and `entities/`.
- **Tests (`lib/base/{kernel,spell}/test/`):** Run at `-o:none`, `-o:minimal`, and `-o:speed`, including x86 `.V2`/`.V3` VEX-leak disassembly checks, guard-page boundary tests, and cross-target builds (`darwin_arm64`, `linux_{arm64,amd64,riscv64}`, `windows_amd64`, `freestanding_{amd64_sysv,wasm32}`, `wasi_wasm32`).
