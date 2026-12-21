# Builtins Reference

All `sq` builtins live in stury's shared query library and use canonical `snake_case` names.

**Category notation in signatures:**
- **`seq`**: accepts either a **Sequence** or an **array**, consuming it whole to reduce or reshape it.
- **`x`, `s`, `n`, `obj`, `v`**: single **Value** parameter. Passing a **Sequence** to one single-value parameter automatically maps the call element-wise over that sequence, omitting `absent` results and returning a **Sequence** (passing a Sequence to more than one single-value parameter in the same call is a compile-time error).
- **`-> Sequence`**: returns a lazy Sequence (consumed by `for`, `group`, `yield`, `[...]`, a sequence builtin, or an auto-mapped call).

---

## Aggregates

All aggregate builtins consume a Sequence or array and return a single Value.

| Builtin | Description |
| --- | --- |
| `count(seq)` | Number of elements (`int`). |
| `sum(seq)` | Sum of numeric elements (`null` on empty, matching SQL `SUM()`). |
| `avg(seq)` | Arithmetic mean of numeric elements (`null` on empty). |
| `min(seq)` | Minimum element under total order (preserves view provenance; `null` on empty). |
| `max(seq)` | Maximum element under total order (preserves view provenance; `null` on empty). |
| `first(seq)` | First element (preserves view provenance; `absent` on empty). |
| `last(seq)` | Last element (preserves view provenance; `absent` on empty). |
| `collect(seq)` | Materializes a Sequence or array into a new array. |
| `any(seq)` | `true` if any element is truthy (errors on non-boolean/non-nullish elements). |
| `all(seq)` | `true` if every element is truthy (`true` on empty). |
| `percentile(seq, p)` | Quantile at `p` in `[0, 1]` over numeric elements (`null` if no numbers). |

---

## Sequences, arrays, and sets

| Builtin | Description |
| --- | --- |
| `distinct(seq)` | Array of unique elements by `==` equality, preserving first-seen order. |
| `dedup(seq)` | Order-preserving hash deduplication over a Sequence or array (`NaN`-safe). |
| `sort(seq[, order])` | Stable-sorted array. `order` may be `'asc'` / `'ascending'` / `false` (default) or `'desc'` / `'descending'` / `true`. |
| `reverse(seq)` | Array with elements in reverse order. |
| `flatten(seq[, depth])` | Flattens nested arrays up to `depth` levels (default `1`). |
| `chunk(seq, width)` | Splits elements into non-overlapping sub-arrays of size `width >= 1`. |
| `union(seq_a, seq_b)` | Unique elements appearing in either `seq_a` or `seq_b`, preserving first-seen order. |
| `intersect(seq_a, seq_b)` | Unique elements appearing in both `seq_a` and `seq_b`. |
| `except(seq_a, seq_b)` | Unique elements from `seq_a` not present in `seq_b`. |
| `zip(seq1, seq2, ...) -> Sequence` | Variadic (`>= 1` arguments). Streams `[e1, e2, ...]` tuples across equal-length sequences/arrays without eagerly cloning (errors if lengths differ). |

---

## Strings and text

| Builtin | Description |
| --- | --- |
| `trim(s[, chars])` | Strips leading and trailing whitespace (or any byte in `chars`). |
| `ltrim(s[, chars])` | Strips leading whitespace (or any byte in `chars`). |
| `rtrim(s[, chars])` | Strips trailing whitespace (or any byte in `chars`). |
| `lower(s)` | ASCII lowercase conversion. |
| `upper(s)` | ASCII uppercase conversion. |
| `split(s, sep[, max_splits])` | Splits `s` on literal `sep` into an array (at most `max_splits` splits when supplied). |
| `str_join(seq[, sep])` | Joins scalar elements of a Sequence or array into one string separated by `sep` (default `""`). Skips `null` and `absent` elements; formats numbers/booleans/temporals to text; errors on array/object elements. |
| `replace(s, old, new[, count])` | Replaces literal occurrences of `old` with `new` (all occurrences unless `count` is given). |
| `starts_with(s, prefix)` | `true` if `s` starts with `prefix`. |
| `ends_with(s, suffix)` | `true` if `s` ends with `suffix`. |
| `substr(s, start[, len])` | Substring in **UTF-8 codepoint** units. Negative `start` counts from the end; `len` caps codepoint count. |
| `clean_whitespace(s)` | Trims leading/trailing whitespace and collapses internal runs of whitespace to single spaces. |
| `pad_left(s, width[, fill])` | Left-pads `s` to `width` characters using `fill` (default `' '`). |
| `pad_right(s, width[, fill])` | Right-pads `s` to `width` characters using `fill` (default `' '`). |
| `to_snake(s)` | Converts identifier/phrase to `snake_case`. |
| `to_camel(s)` | Converts identifier/phrase to `camelCase`. |
| `to_kebab(s)` | Converts identifier/phrase to `kebab-case`. |
| `to_pascal(s)` | Converts identifier/phrase to `PascalCase`. |
| `graphemes(s)` | Array of Unicode extended grapheme clusters in `s`. |
| `grapheme_length(s)` | Count of extended grapheme clusters in `s`. |
| `grapheme_slice(s, start[, end])` | Slices `s` by extended grapheme cluster indices `[start, end)`. |
| `byte_length(s_or_bytes)` | Length in bytes of a `string` or `bytes` value. |
| `codepoint_length(s)` | Number of UTF-8 Unicode codepoints in `s`. |

```sq
# Examples
str_join(['a', null, 'b', 'c'], ', ')          # "a, b, c"
str_join(lower(trim(input.tags[*])), ', ')
to_kebab('hello world')                        # "hello-world"
```

---

## Conversions

Strict `to_*` builtins raise a runtime error on incompatible values or `absent`. Fallible `try_*` builtins return `absent` instead of raising a conversion error (and pass `absent` through as `absent`), pairing naturally with `??`.

| Strict | Fallible | Behavior |
| --- | --- | --- |
| `to_string(x)` | `try_string(x)` | Converts scalar to text; serializes arrays/objects as compact JSON. Rejects `pattern`. |
| `to_int(x)` | `try_int(x)` | Exact `i64` from numbers (truncating finite floats toward zero) or trimmed integer strings (`+`/`-` digits). |
| `to_float(x)` | `try_float(x)` | IEEE 754 `f64` from numbers or trimmed finite numeric strings. |
| `to_number(x)` | `try_number(x)` | Exact integer or `f64` from numbers or trimmed finite numeric strings. |
| `to_bool(x)` | `try_bool(x)` | From bools, exact/finite numbers (`!= 0`, including huge exact integers whose `f64` conversion overflows to `±Inf`), or case-insensitive `'true'`/`'false'` strings. |
| `to_bytes(x)` | `try_bytes(x)` | From `bytes` or UTF-8 `string` bytes. |
| `to_date(x)` | `try_date(x)` | Native calendar date (`YYYY-MM-DD`) from date value or ISO date string. |
| `to_time(x)` | `try_time(x)` | Native local time (`HH:MM[:SS[.frac]]`) from time value or ISO time string. |
| `to_datetime(x)` | `try_datetime(x)` | Native offset or local datetime from datetime value or RFC 3339/ISO string. |

---

## Regex, patterns, and search

| Builtin | Description |
| --- | --- |
| `matches(subject, pattern)` | Returns `true` if `subject` matches `~r/.../`, `~g/.../`, `~p{ ... }`, or a `~peg{ ... }` / `~peg#{ ... }#` grammar (whole-string recognition without tree allocation for PEG grammars; non-strings return `false`). |
| `parse(text, grammar[, options])` | Parses `text` with a compiled `~peg{ ... }` / `~peg#{ ... }#` grammar into a native document value with `loc()` provenance. Options: `{ rule: 'name', partial: bool }`. Raises a runtime error with furthest failure `line:col` and rule name on mismatch. See [Parsing Expression Grammars](peg.md). |
| `try_parse(text, grammar[, options])` | Fallible variant of `parse()`: returns `absent` on parse mismatch or non-string/`absent` input (composes with `??` and `try_parse(seq, g)`), while still raising budget, depth, memory, and invalid-option errors. |
| `regex_match(s, pattern[, flags])` | First match record `{ value, string, offset, length, captures }` (codepoint `offset`/`length`), or `null` on no match. `pattern` may be a `~r/.../` literal or string; `flags` is an optional string of `i`, `m`, `s`, `x`. |
| `regex_capture(s, pattern[, flags])` | Named captures object `{ name: text \| null, ... }` for the first match, or `null` on no match. |
| `regex_replace(s, pattern, repl[, flags])` | Replaces the **first** regex match. `repl` expands `$0`..`$99`, `${name}`, and `$$`. |
| `regex_replace_all(s, pattern, repl[, flags])` | Replaces **all** non-overlapping regex matches using the same `$0`/`${name}`/`$$` expansion rules. |
| `search(subject, pattern[, options]) -> Sequence` | Universal pattern search over strings, document trees, and raw source slices. See [Patterns and Universal Search](patterns-and-search.md#universal-searchsubject-pattern-options). |
| `raw(v)` | Original verbatim source text slice for a document-backed view, or `absent`. |
| `text(v)` | Plain text content of a string, XML/HTML markup node, or container (`\n`-joined scalars). |

---

## Math

| Builtin | Description |
| --- | --- |
| `abs(x)` | Absolute value (preserves exact integer when possible). |
| `floor(x)` | Greatest integer `<= x`. |
| `ceil(x)` | Smallest integer `>= x`. |
| `round(x[, digits])` | Rounds `x` to `digits` decimal places (default `0`). |
| `trunc(x)` | Truncates fractional part toward zero. |
| `sqrt(x)` | Square root (`f64`). |
| `pow(base, exp)` | Exponentiation `base^exp` (`f64`). |
| `clamp(x, lo, hi)` | Clamps `x` into `[lo, hi]`. |
| `log(x)` | Natural logarithm (`ln`). |
| `log10(x)` | Base-10 logarithm. |
| `log2(x)` | Base-2 logarithm. |
| `exp(x)` | Exponential `e^x`. |
| `sin(x)`, `cos(x)`, `tan(x)` | Trigonometric functions (radians). |

---

## Statistics

All single-series statistics accept a **Sequence** or array; bivariate statistics accept two Sequences or arrays.

| Builtin | Description |
| --- | --- |
| `median(seq)` | Median of numeric elements (`null` on empty). |
| `variance(seq)` | Population variance. |
| `stddev(seq)` | Population standard deviation. |
| `sample_variance(seq)` | Sample variance (Bessel-corrected, `N - 1`). |
| `sample_stddev(seq)` | Sample standard deviation (`N - 1`). |
| `iqr(seq)` | Interquartile range (`Q3 - Q1`). |
| `mad(seq)` | Median absolute deviation. |
| `mode(seq)` | Most frequent value in `seq`. |
| `corr(xs, ys)` | Pearson correlation coefficient between two numeric series. |
| `cov(xs, ys)` | Covariance between two numeric series. |
| `linreg(xs, ys)` | Ordinary least-squares linear regression object (`slope`, `intercept`, `r2`, etc.). |
| `zscore(seq)` | Array of z-score standardized values `(x - mean) / stddev`. |
| `minmax_scale(seq)` | Array of values scaled to `[0, 1]`. |
| `fractions(seq)` | Array of proportions `x / sum(seq)` (`null` elements when total is `0`). |
| `frequency(seq)` | Frequency table of distinct values and counts (sorted by `sq` value collation order). |
| `histogram(seq, bins)` | Fixed-bin histogram over numeric values (`bins >= 1`). |
| `ewma(seq, alpha)` | Final exponentially weighted moving average scalar with smoothing factor `alpha` (`null` on empty). |
| `summary(seq)` | Descriptive statistics summary object (`count`, `min`, `max`, `mean`, `median`, `stddev`, etc.; `null` on empty in `sq`, `[]` in `query`). |

---

## Time-series and sliding windows

All time-series builtins accept a **Sequence** or array and return an array.

| Builtin | Description |
| --- | --- |
| `cumsum(seq)` | Cumulative (running) sum of numeric elements. |
| `cummin(seq)` | Cumulative (running) minimum of numeric elements. |
| `cummax(seq)` | Cumulative (running) maximum of numeric elements. |
| `deltas(seq)` | First differences `x[i] - x[i - 1]` (length `max(0, n - 1)`). |
| `moving_avg(seq, window)` | Simple moving average over sliding windows of size `window >= 1`. |
| `pct_change(seq)` | Step-to-step relative change `(x[i] - x[i - 1]) / x[i - 1]` (`null` when `x[i - 1] == 0`). |
| `windows(seq, size)` | Sliding sub-arrays of length `size >= 1` advancing by 1. |
| `fill_forward(seq)` | Carries the last non-`null` scalar (or per-key value across objects) forward into subsequent `null` slots. |
| `fill_backward(seq)` | Carries the next non-`null` scalar (or per-key value across objects) backward into preceding `null` slots. |

---

## Dates, times, and durations

| Builtin | Description |
| --- | --- |
| `to_rfc3339(ts)` | Formats Unix epoch seconds or an ISO-8601 timestamp string as a UTC RFC 3339 string (`YYYY-MM-DDTHH:MM:SSZ`). |
| `from_rfc3339(s)` | Parses an RFC 3339 timestamp string into Unix epoch seconds. |
| `date_trunc(ts, unit)` | Truncates a UTC RFC 3339 / ISO-8601 timestamp string (or native temporal value) to `'year'`, `'month'`, `'week'` (ISO Monday), `'day'`, `'hour'`, `'minute'`, or `'second'`; returns UTC RFC 3339 string. |
| `date_part(ts, unit)` | Extracts an integer calendar field from a UTC timestamp: `'year'`, `'month'` (`1..12`), `'day'` (`1..31`), `'dow'` (`0`=Sun..`6`=Sat), `'doy'` (`1..366`), `'hour'`, `'minute'`, `'second'`, or `'epoch'`. |
| `parse_duration(s)` | Parses compact duration strings like `'1h30m'`, `'2d4h15s'`, `'-5m'`, `'500ms'`, `'1.5h'` into seconds (exact integer when whole, `f64` when fractional). |
| `format_duration(seconds)` | Formats a numeric duration in seconds as a compact human-readable duration string (sub-millisecond values truncate/round to `'0s'`). |

---

## Encodings, digests, parsing, formatting, and addresses

### Cryptographic digests and HMAC

All digest builtins accept a `string` or `bytes` input and return lowercase hex (except `crc32`, which returns an integer).

| Builtin | Description |
| --- | --- |
| `md5(x)` | MD5 digest (32-char lowercase hex). |
| `sha1(x)` | SHA-1 digest (40-char lowercase hex). |
| `sha256(x)` | SHA-256 digest (64-char lowercase hex). |
| `sha512(x)` | SHA-512 digest (128-char lowercase hex). |
| `crc32(x)` | IEEE CRC-32 checksum (`int`). |
| `hmac_sha256(x, key)` | HMAC-SHA256 digest (lowercase hex; `x` accepts `string` or `bytes`, `key` must be `string`). |
| `hmac_sha512(x, key)` | HMAC-SHA512 digest (lowercase hex; `x` accepts `string` or `bytes`, `key` must be `string`). |

### Encodings and escaping

| Builtin | Description |
| --- | --- |
| `hex_encode(x)` / `hex_decode(s)` | Lowercase hex encoding (accepts string or bytes) and strict hex decoding. |
| `base32_encode(x)` / `base32_decode(s)` | Standard RFC 4648 base32 encoding (with `=` padding) and decoding (padding optional). |
| `base58_encode(x)` / `base58_decode(s)` | Bitcoin-alphabet base58 encoding (preserving leading zero bytes as `'1'`) and decoding. |
| `base64_encode(x)` / `base64_decode(s)` | Standard RFC 4648 base64 with `=` padding. |
| `base64url_encode(x)` / `base64url_decode(s)` | URL-safe RFC 4648 base64 without padding. |
| `uri_encode(s)` / `uri_decode(s)` | Percent-encoding and decoding for URI components. |
| `html_escape(s)` | Escapes `&`, `<`, `>`, `"`, and `'` for HTML text/attribute safety. |
| `uuid_v7([ms])` | Generates an RFC 9562 UUIDv7 string using host random and clock hooks (or explicit Unix epoch milliseconds `ms` in `[0, 2^48 - 1]`). |

### Structured string parsers and `numfmt`

| Builtin | Description |
| --- | --- |
| `parse_url(s)` | Parses a URL into `{ scheme, host, port, path, query, fragment, ... }`. |
| `parse_query_string(s)` | Parses an `a=1&b=2` query string into an object. |
| `parse_logfmt(s)` | Parses a `key=value key2="quoted"` logfmt line into an object. |
| `numfmt(x, spec)` | Formats finite number `x` using a printf-like format string `spec`. |

#### `numfmt(x, spec)` format string syntax

`spec` contains literal text (with `%%` for a literal `%`) and **exactly one** conversion specifier `%[flags][width][.precision]conversion`:

- **Conversions:**
  - `d` — decimal integer (truncates toward zero; exact for integers of any size).
  - `f` — fixed-point decimal (`f64`, default precision `6`).
  - `e` — scientific notation (`f64`, default precision `6`).
- **Flags:**
  - `,` — insert `,` thousands grouping separators on the integer part (for `d` and `f`).
  - `0` — zero-pad to `width`.
  - `-` — left-align (pad on the right).
- **Limits:** `width <= 1000`, `precision <= 100`. Non-finite numbers (`NaN`, `Infinity`) and malformed specs raise a runtime error.

```sq
numfmt(1234567.891, '$%,.2f')    # "$1,234,567.89"
numfmt(42, '%05d')               # "00042"
numfmt(0.875 * 100, '%.1f%%')    # "87.5%"
numfmt(0.00042, '%.2e')          # "4.20e-04"
```

### IP addresses and CIDR

| Builtin | Description |
| --- | --- |
| `ip_valid(x)` | `true` if `x` is a valid IPv4 or IPv6 address string (`false` otherwise). |
| `ip_class(s)` | Address classification (`'loopback'`, `'private'`, `'link-local'`, `'multicast'`, `'unspecified'`, or `'global'`). Unmaps `::ffff:a.b.c.d` to IPv4. |
| `ip_canonical(s)` | Canonical normalized IPv4/IPv6 string (compressed IPv6, stripped leading zeros). |
| `ip_in_cidr(addr, cidr)` | `true` if IP address `addr` falls within network `cidr` (e.g. `ip_in_cidr('10.0.0.7', '10.0.0.0/8')`). Treats IPv4-mapped IPv6 as IPv6 (does not match IPv4 CIDRs). |

---

## Objects, inspection, and reshaping

| Builtin | Description |
| --- | --- |
| `keys(x)` | Array of sorted/ordered keys for an object, or indices `0..n-1` for an array. |
| `values(x)` | Array of member values for an object, or a shallow copy of array elements. |
| `members(obj)` | Array of `{ key, value }` records for an object. |
| `from_members(seq)` | Inverse of `members`: builds an object from `{ key, value }` records. `key` must be a string; a record whose `value` is `absent` is skipped, and a repeated key keeps its first position with the last value, as in an object literal. |
| `has(x, key)` | `true` if object `x` has string member `key`, or array `x` has valid non-negative integer index `key`. Returns `false` for `null`/`absent`. |
| `type(x)` | Type name string: `'absent'`, `'null'`, `'boolean'`, `'number'`, `'string'`, `'bytes'`, `'date'`, `'time'`, `'datetime'`, `'array'`, `'object'`, `'pattern'`, or `'grammar'`. |
| `present(x)` | `false` only for `absent`; `true` for `null` and all other values. |
| `entry_count(obj)` | Number of entries in an object (`int`). |
| `is_empty(x)` | `true` for `absent`, `null`, empty array/object/string/bytes; `false` otherwise. |
| `nullif(a, b)` | Returns `null` if `a == b`, otherwise returns `a`. |
| `deep_merge(a, b)` | Recursively merges two objects (right wins on non-object conflicts). |
| `merge_patch(target, patch)` | Applies an RFC 7396 JSON Merge Patch to `target` (`null` values delete keys; non-object patches replace `target`). |
| `flatten_keys(obj[, sep])` | Flattens nested objects into a single-level object with `sep`-joined keys (default `'.'`). |
| `unflatten_keys(obj[, sep])` | Expands `sep`-delimited flat keys back into nested objects (default `'.'`). |
| `rename_keys(obj, map)` | Renames object keys according to `{ old_name: new_name }` map object. |
| `prune_nulls(x)` | Recursively removes `null` entries from objects and arrays, keeping empty containers. |
| `prune(x)` | Recursively removes `null` entries and empty `{}`/`[]` containers bottom-up. |
| `pivot(seq, id_keys, col_key, val_key)` | Reshapes long-format rows into wide rows grouped by `id_keys` (array of key names or single key name), pivoting `col_key` values into columns with values from `val_key`. |
| `melt(seq, id_keys[, var_name[, val_name]])` | Reshapes wide-format rows into long rows preserving `id_keys` (array of key names or single key name), emitting `var_name` (default `'variable'`) and `val_name` (default `'value'`). |
| `unnest(x, field)` | Explodes array values at `field` across an object or Sequence/array of objects (`[]`/`null`/missing drops the row; scalars keep one row). |
| `unsparsify(seq[, default])` | Normalizes a Sequence or array of objects to the union of all keys in first-seen order, filling missing keys with `default` (default `null`) while keeping explicit `null` values. |
| `infer_type(x)` | Recursively parses string scalars (`'null'`, `'true'`, `'false'`, strict JSON numbers) into typed JSON values across nested objects/arrays. |

---

## Facts and provenance

| Builtin | Description |
| --- | --- |
| `facts(v)` | Array of `{ kind, name?, value }` records for every fact and attribute attached to `v`. |
| `fact(v, name)` | Reads fact `name` dynamically (leading `@` optional). Repeated facts return `[]` when missing; scalar facts return `absent`. |
| `attr(v, name)` | Reads XML/HTML attribute `name` dynamically (`absent` when missing). |
| `copy_facts(value, from)` | Returns `value` annotated with all writable facts and attributes from `from`. |
| `loc([v])` | Returns `{ offset, line?, column?, format?, file? }` for view `v` (defaults to `input`), or `absent`. |
| `source_format([v])` | Returns `{ format }` for document-backed view `v` (defaults to `input`), or `absent`. |
| `plain(v)` | Recursively strips view origin and all facts/attributes (`absent` stays `absent`). |

---

## Codecs and selectors

| Builtin | Description |
| --- | --- |
| `decode(data, format)` | Parses a string or bytes payload using stury's host codec for `format` (e.g. `'json'`, `'yaml'`, `'toml'`, `'csv'`, `'xml'`, `'ini'`, `'dotenv'`, `'cbor'`, `'msgpack'`). Exactly 2 arguments. |
| `try_decode(data, format)` | Like `decode`, but returns `absent` on malformed input, non-string/bytes input, or `absent` (still raises on unsupported formats or budget errors). Exactly 2 arguments. Composes with `??` and drops failed items when mapped over a sequence (`try_decode(seq, 'json')`). |
| `encode(value, format)` | Serializes `value` into a string or bytes using stury's host codec for `format`. Exactly 2 arguments. |

> **Note on selectors:** `css`, `xpath`, and `jsonpath` are not wired as standalone builtins in `sq` (calling them raises an error without a host selector provider). Use stury's cross-language embeds `~css{ ... }`, `~xpath{ ... }`, and `~jsonpath{ ... }` from jq or SQL, or combine `~sq{ ... }` inside jq/SQL.
