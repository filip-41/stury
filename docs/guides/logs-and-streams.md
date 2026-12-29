# Parsing, tailing, and triaging logs

Production logs rarely arrive clean. One file is gzipped NDJSON, another is raw text in Windows-1252, a third has two truncated records in the middle of a million valid lines, and another is still growing on disk.

`stury` handles those cases in a single streaming pass: it reads records without loading whole files into memory, turns plain text into typed fields, quarantines broken rows instead of aborting, and tails live files across log rotation.

Here is a quick look at summarizing [`playground/files/access.ndjson`](../../playground/files/access.ndjson), grouping requests by whether the client IP is private or global:

```sh
stury --sq '
group r in inputs by cls = ip_class(r.ip) into g {
  yield { class: cls, requests: count(g), avg_ms: avg(g[*].ms) }
}
' playground/files/access.ndjson
```

```json
{
  "class": "private",
  "requests": 2,
  "avg_ms": 230
}
{
  "class": "global",
  "requests": 1,
  "avg_ms": 80
}
```

Every `sq` example below passes `--sq` explicitly because `stury` defaults to `--jq` unless you set `query_lang = "sq"` under `[defaults]` in `stury.toml`.

## Streaming NDJSON and RFC 7464 JSON sequences

When you run a `jq` filter over an NDJSON file, `stury` evaluates each line on its own. To aggregate across lines in `jq`, you usually pass `-s` (`--slurp`), which reads every record into a single in-memory array before running your filter.

In `--sq`, the built-in `inputs` binding exposes the entire stream directly without `-s`. Grouping, filtering, and counting over `inputs` runs as a streaming pipeline and keeps memory bounded even on multi-gigabyte log files:

```sh
stury --sq '
for r in inputs where r.ms >= 120 {
  yield { ip: r.ip, ms: r.ms }
}
' playground/files/access.ndjson
```

Some log shippers emit RFC 7464 JSON text sequences instead of newline-delimited JSON, prefixing each record with an ASCII Record Separator byte (`0x1E`). Pass `--seq` to read and write RFC 7464 sequences (or `--to json-seq` when converting from another format):

```sh
# Convert NDJSON into an RFC 7464 sequence
stury --to json-seq --sq 'for r in inputs { yield r }' playground/files/access.ndjson > access.jsonseq

# Filter the sequence and keep RFC 7464 framing on output
stury --seq --sq '
for r in inputs where r.ms >= 120 {
  yield { ip: r.ip, ms: r.ms }
}
' access.jsonseq
```

If an RFC 7464 stream contains a corrupt or truncated record during `--jq` or navigation queries (`--jsonpath`, `--xpath`, `--css`), `stury` reports it on stderr and keeps going to the next `0x1E` boundary.

## Compressed logs and text encodings

You do not need `zcat`, `zstdcat`, or `iconv` in front of `stury` for common log archives. On read, `stury` sniffs magic bytes and decompresses gzip (`.gz`), Zstandard (`.zst`), LZ4 (`.lz4`), bzip2 (`.bz2`), and XZ (`.xz`) streams automatically:

```sh
stury --sq 'count(inputs)' access.ndjson.gz
stury --sq 'count(inputs)' access.ndjson.zst
stury --sq 'count(inputs)' access.ndjson.lz4
```

You can also pass `--decompress` explicitly to state that intent in scripts (and `stury edit` requires `--decompress` before opening a compressed input). Brotli is not built in; pipe `.br` files through `brotli -dc` first.

To write compressed output directly, pass `--compress` (`gzip`, `zstd`, or `lz4`) with an optional `--compress-level N` (Gzip defaults to `6` in `0..=9`; Zstd defaults to `3`):

```sh
stury fmt --compress gzip --compress-level 6 -o access.ndjson.gz playground/files/access.ndjson
stury fmt --compress zstd --compress-level 3 -o access.ndjson.zst playground/files/access.ndjson
stury fmt --compress lz4 -o access.ndjson.lz4 playground/files/access.ndjson
```

`--compress-level` requires `--compress`, and `--compress` cannot be combined with `--in-place`, `--check`, or `--diff`.

For legacy Windows or mainframe logs that are not UTF-8, pass `--encoding`:

| Value | Input encoding |
| --- | --- |
| `auto` | Auto-detect BOM or UTF-8 (default) |
| `utf-8` | Strict UTF-8 |
| `utf-16le`, `utf-16be` | UTF-16 little-endian or big-endian |
| `utf-32le`, `utf-32be` | UTF-32 little-endian or big-endian |
| `latin1` | ISO-8859-1 |
| `windows-1252` | Windows-1252 (maps bytes `0x80`..`0x9F` like `€`) |

Add `--encoding-lossy` when a log file has occasional invalid byte sequences and you prefer Unicode replacement characters (U+FFFD) over a read error:

```sh
stury --encoding windows-1252 --from ndjson '.' win1252.ndjson
stury --encoding utf-16le --from ndjson '.' utf16.ndjson
stury --encoding utf-8 --encoding-lossy --from ndjson '.' badutf8.ndjson
```

## Turning plain-text logs into structured data

When logs are plain text rather than JSON, start with the native `logfmt`/CLF reader for standard key-value or access logs, and reach for `-R --peg` or `--sq` regex fragments for custom line formats.

### Native `logfmt` and CLF/Combined access logs

For structured `logfmt` (`key=value` and bare boolean keys) or Apache/Nginx Common and Combined access logs, `stury` parses lines directly with a streaming zero-DOM reader — no `--peg` grammar or `-R` flag needed:

```sh
# Query logfmt directly with SQL
stury --from logfmt --sql '
SELECT level, COUNT(*) AS events
FROM _
GROUP BY level
ORDER BY events DESC
' --table app.logfmt

# Parse strict Apache/Nginx CLF/Combined access logs
stury --from clf --sql '
SELECT status, COUNT(*) AS hits
FROM _
GROUP BY status
ORDER BY hits DESC
' --table access.log

# Stream-convert logfmt logs directly to NDJSON or Parquet
stury fmt --from logfmt --to ndjson app.logfmt -o app.ndjson
stury fmt --from clf --to parquet access.log -o access.parquet
```

Use `--from logfmt` to auto-detect logfmt vs. CLF lines, or `--from clf` (`combined-log`, `access-log`) to enforce strict CLF/Combined parsing.

### Line-by-line extraction with `-R --peg`

Pass `-R` (`--raw-input`) with `--peg` to parse each line with a Parsing Expression Grammar and emit typed JSON (or CSV, Parquet, YAML via `--to`). Built-in Grok atoms such as `%{IPV4}`, `%{IPV6}`, `%{UUID}`, and `%{TIMESTAMP_ISO8601}` expand at compile time, and coercions (`:int`, `:float`, `:bool`, `:date`, `:timestamp`) convert matched text into native types.

Suppose `app.log` contains lines like:

```text
2026-04-12T08:15:01Z 10.0.0.7 GET /cart 200 12.4
2026-04-12T08:15:02Z 203.0.113.9 POST /checkout 502 481.2
```

Parse every line into structured records with:

```sh
stury -R --peg '
line <- {
  ts: %{TIMESTAMP_ISO8601} :timestamp, " ",
  ip: %{IPV4}, " ",
  method: [A-Z]+, " ",
  path: [^ ]+, " ",
  status: [0-9]+ :int, " ",
  ms: [0-9.]+ :float
}
' app.log
```

```json
{
  "ts": "2026-04-12T08:15:01",
  "ip": "10.0.0.7",
  "method": "GET",
  "path": "/cart",
  "status": 200,
  "ms": 12.4
}
{
  "ts": "2026-04-12T08:15:02",
  "ip": "203.0.113.9",
  "method": "POST",
  "path": "/checkout",
  "status": 502,
  "ms": 481.2
}
```

Grok atoms also support shorthand named captures such as `%{IPV4:ip}` or `%{TIMESTAMP_ISO8601:ts:timestamp}` directly inside `{ ... }`. Do not write both an outer field label and an inner Grok name (`ts: %{TIMESTAMP_ISO8601:ts:timestamp}`), or the result will nest as `{"ts": {"ts": "..."}}`.

### Composable typed regex fragments in `--sq`

For quick log scraping inside `--sq`, you can bind small regex pieces with `let` and splice them into a larger `~r/.../` pattern using `%{frag:name:type}` (`:int`, `:float`, or `:bool`). Coercions happen during matching, so you can filter numerically right away:

```sh
stury -R -s --sq '
let ip   = ~r/\d{1,3}(?:\.\d{1,3}){3}/
let uint = ~r/\d+/
let flt  = ~r/\d+(?:\.\d+)?/
let pat  = ~r/^(?<ts>\S+) %{ip:client} (?<method>[A-Z]+) (?<path>\S+) %{uint:status:int} %{flt:ms:float}$/m

for m in search(input, pat) {
  where m.captures.status >= 500
  yield {
    client: m.captures.client,
    path:   m.captures.path,
    status: m.captures.status,
    ms:     m.captures.ms,
  }
}
' app.log
```

```json
{
  "client": "203.0.113.9",
  "path": "/checkout",
  "status": 502,
  "ms": 481.2
}
```

### Embedded field helpers (`parse_logfmt`, URLs, and IPs) from `std/net`

When a logfmt string, URL, or IP address sits inside a JSON or CSV field rather than spanning the whole file, `sq`'s `std/net` helpers (`parse_logfmt`, `parse_url`, `parse_query`, `ip_class`, `ip_valid`, `ip_canonical`, `ip_in_cidr`) decode it inline:

Parsing a logfmt line from stdin:

```sh
printf 'ts=2026-04-12T08:15:01Z level=error ip=10.0.0.7 msg="upstream timeout" ms=340\n' \
| stury -R --sq '
import "std/net" as net
let row = net.parse_logfmt(input)
{
  level: row.level,
  ip:    row.ip,
  scope: net.ip_class(row.ip),
  msg:   row.msg,
  ms:    to_int(row.ms),
}
'
```

```json
{
  "level": "error",
  "ip": "10.0.0.7",
  "scope": "private",
  "msg": "upstream timeout",
  "ms": 340
}
```

Breaking down URLs and classifying client IPs in [`playground/files/access.ndjson`](../../playground/files/access.ndjson):

```sh
stury --sq '
import "std/net" as net
for r in inputs {
  let u = net.parse_url(r.url)
  yield { host: u.host, path: u.path, query: u.query, ip_scope: net.ip_class(r.ip), ms: r.ms }
}
' playground/files/access.ndjson
```

```json
{
  "host": "shop.example",
  "path": "/cart",
  "query": "item=3",
  "ip_scope": "private",
  "ms": 120
}
{
  "host": "shop.example",
  "path": "/home",
  "query": null,
  "ip_scope": "global",
  "ms": 80
}
{
  "host": "shop.example",
  "path": "/cart",
  "query": "item=9",
  "ip_scope": "private",
  "ms": 340
}
```

## Triaging dirty logs without crashing pipelines

By default, one malformed line in an NDJSON or CSV file stops the run with exit code `5`. When you want valid records to keep flowing while broken lines are tracked separately, combine `--skip-bad`, `--quarantine`, and circuit breakers.

Suppose `dirty.ndjson` has two corrupt lines mixed in with three valid ones:

```text
{"url":"https://shop.example/home","ms":80}
{broken json line
{"url":"https://shop.example/cart","ms":340}
{"url":"https://shop.example/pay","ms":
{"url":"https://shop.example/done","ms":55}
```

To drop broken lines silently and process the rest, pass `--skip-bad`:

```sh
stury --skip-bad -c '.ms' dirty.ndjson
```

```text
80
340
55
```

To keep a record of every failed line alongside the reason it failed, pass `--quarantine FILE` (which enables `--skip-bad` automatically). `--quarantine` takes a file path rather than `-`; pass `/dev/stderr` if you want quarantine records on stderr instead of a file:

```sh
stury --quarantine bad.ndjson -c '{url, ms}' dirty.ndjson
```

Stdout receives the three valid records, while `bad.ndjson` gets one NDJSON envelope per rejected line:

```json
{"record":2,"at":"dirty.ndjson:2:2","text":"{broken json line","problem":{"title":"Bad record","status":400,"errors":[{"pointer":"","code":"json.parse","message":"unexpected character"}]}}
{"record":4,"at":"dirty.ndjson:4:40","text":"{\"url\":\"https://shop.example/pay\",\"ms\":","problem":{"title":"Bad record","status":400,"errors":[{"pointer":"","code":"json.parse","message":"unexpected end of input"}]}}
```

Each quarantine envelope has these fields:

| Field | Meaning |
| --- | --- |
| `record` | 1-based record or line number |
| `at` | `file:line:column` location of the failure |
| `text` | Raw offending text (capped at 64 KiB; redacted if `--redact /PTR` is set) |
| `truncated` | Present and `true` only when `text` exceeded 64 KiB and was truncated |
| `problem.title` | Short summary such as `"Bad record"` or `"Bad header"` |
| `problem.status` | Numeric error status (`400` for parse failures) |
| `problem.errors` | List of `{ pointer, code, message }` objects describing each failure |

Quarantining works with `--sq`, `--jq`, `--sql`, `fmt`, and `validate`. If you want pipelines to tolerate occasional corruption but fail loud when a whole file is broken, add a circuit breaker:

- `--max-bad-rows N` aborts as soon as the bad row count exceeds `N`.
- `--max-bad-ratio R` (`0.0` to `1.0`) aborts if the fraction of bad rows exceeds `R`. Mid-stream checks begin after 20 rows so a single early error does not trip a tight ratio; the exact ratio is always checked again at EOF.

When either circuit breaker trips, `stury` flushes the quarantine file, writes a diagnostic to stderr, and exits with code `5`:

```sh
stury --quarantine bad.ndjson --max-bad-rows 1 -c '.ms' dirty.ndjson
# stdout:
# 80
# 340
# stderr:
# stury: quarantine circuit breaker tripped at dirty.ndjson:4:40: 2 bad rows exceeded --max-bad-rows 1
# exit code: 5
```

```sh
stury --skip-bad --max-bad-ratio 0.25 -c '.ms' dirty.ndjson
# stderr:
# stury: quarantine circuit breaker tripped: bad row ratio 0.4000 (2/5) exceeded --max-bad-ratio 0.25
# exit code: 5
```

## Live tailing with `--follow` (`-F`)

Use `-F` (`--follow`) to watch one or more growing log files, filtering and formatting each new record as it lands. Unlike `tail -f | jq`, a single `stury -F` process tracks multiple files, flushes stdout after every record, and follows files across truncation and log rotation.

By default, `--follow` seeks to the end of each file and waits for new lines. Pass `--from-start` to read existing lines from byte 0 first, and `--follow-max-events N` when you want a test or script to stop cleanly after `N` emitted results:

```sh
# Tail NDJSON and emit only slow requests (compact JSON by default)
stury -F 'select(.ms >= 100) | {ip, ms}' /var/log/app/access.ndjson

# Same filter with --sq, reading from byte 0 and stopping after 2 matches
stury -F --from-start --follow-max-events 2 --sq '
if input.ms >= 100 then { ip: input.ip, ms: input.ms } else absent
' playground/files/access.ndjson
```

```json
{"ip":"10.0.0.7","ms":120}
{"ip":"10.0.0.8","ms":340}
```

`--follow` works across three framing modes:

1. **NDJSON** (default): parses each newline-delimited JSON line.
2. **RFC 7464 JSON sequences** (`--seq`, or `.jsonseq` / `--from json-seq`): splits on `0x1E` or newlines.
3. **Raw text lines** (`-R`, often paired with `-r` to print unquoted strings): passes each line as a string to your filter.

```sh
# Watch a plain-text log and print matching lines unquoted
stury -F -R -r 'select(startswith("ERROR"))' /var/log/app/service.log
```

`--follow` handles production log lifecycles directly:

- Idle polling defaults to 25 ms; tune it with `--follow-poll-ms N`.
- Pass `--skip-bad` to log malformed lines to stderr and keep following instead of exiting.
- When a file shrinks below the current read offset (as with `copytruncate`), `stury` prints `stury: <path>: file truncated` to stderr and rewinds to byte 0.
- On Unix, when the path's inode or device changes or the open file is unlinked (standard `logrotate` rename-and-recreate), `stury` prints `stury: <path>: file replaced` to stderr and opens the new file from byte 0.
- Partial lines stay in a carry buffer capped at 64 MiB by default. Lower or raise that cap with `--max-memory BYTES` (plain integer, no suffix); if a single record exceeds the limit, `stury` exits with code `5`.
- Pressing `Ctrl-C` (SIGINT) stops the loop cleanly and exits with code `130`.

## Tumbling and sliding windows (`--every` / `--window`)

Combine `--every DUR` (and optional `--window DUR`) with `--follow` or batch streams to aggregate incoming events into time windows without an external stream processor:

```sh
# 10-second tumbling window over a live NDJSON stream
stury -F --every 10s --sql '
SELECT level, COUNT(*) AS n
FROM _
GROUP BY level
' app.ndjson

# 1-minute sliding window emitted every 10 seconds, keeping empty ticks
stury -F --every 10s --window 1m --emit-empty --follow-max-events 6 \
  --sql 'SELECT COUNT(*) AS events FROM _' app.ndjson
```

Key flags:

- `--every DUR`: tumbling window interval (e.g. `500ms`, `5s`, `1m30s`).
- `--window DUR`: sliding window span (must be an integer multiple of `--every`, capped at 360 panes).
- `--emit-empty`: emit empty windows on idle ticks (catch-up capped at 10 ticks).
- `--no-window-meta`: suppress `_window_start`, `_window_end`, and `_window_count` metadata fields.

## Performance and safety knobs for large streams

When running `stury` on large log archives or inside shared containers, four flags give direct control over concurrency, memory, flushing, and visibility:

| Flag | What it does |
| --- | --- |
| `--threads N` | Caps the worker pool to `N` threads (default uses available cores; small files under 256 KiB run inline without spawning a pool). |
| `--max-memory BYTES` | Hard byte budget as a plain integer with no suffix (for example, `67108864` for 64 MiB). Caps decompressed input reads, partial line buffers, and execution memory. |
| `--unbuffered` | Flushes stdout after every emitted value even when stdout is piped to another process. |
| `--explain-analyze` | Prints the query plan and per-operator timings, row counts, peak memory, and spilled bytes to stderr. |

Running `--explain-analyze` is the fastest way to verify that a stream query is projecting only the columns it needs and staying inside memory:

```sh
stury --explain-analyze --threads 2 --max-memory 67108864 --unbuffered --sq '
for r in inputs where r.ms >= 100 {
  yield { ip: r.ip, ms: r.ms }
}
' playground/files/access.ndjson
```

Stderr shows the route, plan, and execution profile:

```text
== sq Route ==
mode=relational-plan program_mode=Query uses_facts=false warnings=0
== Optimized Physical Plan ==
Project[ip, ms]
  Filter[ms >= 100]
    Scan[input(0)] proj=[ms, ip]

== Execution Profile ==
Operator               RowsIn    RowsOut  Batches     CPU Time    PeakMem    Spilled
------------------------------------------------------------------------------------
Scan                        0          3        1     247.45us         0B         0B
Filter                      3          2        1      91.20us         0B         0B
Project                     2          2        1       6.62us         0B         0B
Collect                     2          2        1      53.16us       199B         0B
Total: 610.12us (wall; summed operator CPU time: 398.45us)

== sq Analyze ==
route=relational-plan outputs=2 wall_ms=0.920
```

Notice `proj=[ms, ip]` on the `Scan` operator: the `url` field is skipped during scanning because the query never references it.

## See also

- [CLI reference](../cli.md) for all streaming, compression, and exit-code flags
- [Parsing Expression Grammars (`~peg`)](../sq/peg.md) for multi-line logs and nested text formats
- [Patterns and universal search](../sq/patterns-and-search.md) for `~r/.../` regex fragments and `search()`
- [Querying and joining CSV, Parquet, Arrow, and spreadsheets](./tabular-and-analytics.md) for running SQL aggregations over NDJSON and columnar files
- [Validating configs and enforcing rules in CI](./ci-and-validation.md) for schema validation and CI reporting
