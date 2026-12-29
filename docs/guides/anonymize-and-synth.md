# Anonymizing, synthesizing, and outlining data

Three CLI subcommands help you explore unfamiliar files safely, share scrubbed fixtures without leaking sensitive values, and generate deterministic synthetic datasets at scale:

- `stury outline`: budget-bounded structural summary with copyable `jq`, `sq`, or JSON Pointer paths.
- `stury anonymize`: keyed deterministic pseudonymization and heuristic sanitization (zero ambient entropy).
- `stury synth`: deterministic synthetic data generation from JSON Schema, privacy-aware `STSP` sketch profiles, or sample data.

## Structural outlines with `stury outline`

Use `stury outline` before writing a query or handing a large file to an AI agent. It summarizes tree, stream (`ndjson`, `yaml`, `cbor`, `msgpack`, `json-seq`), and columnar/tabular (`csv`, `tsv`, `parquet`, `arrow`, `.sty`, `xlsx`, `ods`, `.dbsty/`) inputs inside a hard byte or token budget:

```sh
stury outline --budget 512 config.yaml
stury outline --budget-tokens 200 --json events.ndjson
stury outline --path-style sq data.json
stury outline metrics.parquet
```

Useful flags: `--budget N` (alias `--budget-bytes`, default `4096`), `--budget-tokens N` (~4 bytes/token), `--max-depth N`, `--path-style jq|sq|json-pointer`, `--to json` / `--json`, `--sheet NAME|IDX` (XLSX/ODS), and CSV/TSV read options.

## Keyed pseudonymization with `stury anonymize`

`stury anonymize` rewrites sensitive fields deterministically using an explicit key so foreign-key joins stay consistent across runs while raw values never leave your environment. It works across CST formats, NDJSON, RFC 7464 JSON-seq, CSV, and TSV:

```sh
# Read a secret key from the environment (never uses ambient OS entropy)
export STURY_ANON_KEY="hex:$(openssl rand -hex 32)"
stury anonymize --key-env STURY_ANON_KEY \
  --rule email=email \
  --rule user.ip=ipv4 \
  events.ndjson -o scrubbed.ndjson

# Opt-in heuristic scan without emitting raw values or requiring a key
stury anonymize --detect-only users.json

# Deterministic non-secret test seed + TOML rule file + report
stury anonymize --seed 42 --rules rules.toml --report-file report.json cfg.yaml
```

Key sources (required unless `--detect-only`): `--key-env VAR`, `--key-file PATH` (`<= 4 KiB`), `--secret-key VAL` (warns on stderr), or `--seed N` (non-secret deterministic mode). Supported rule classes include `email`, `ipv4`, `ipv6`, `uuid`, `phone`, `phone-full`, `string-shape`, `token`, `numeric-bucket:W`, `numeric-jitter:R`, `date-shift:DAYS`, `redact`, `drop`, and `keep`.

Additional controls: `--schema FILE`, `--per-field`, `--preserve-prefix N`, `--full-ip-space`, `--phone-full-hash`, `--per-entity-shift COL`, `--dups refuse`, and `--salt-key TAG`.

## Synthetic data generation with `stury synth`

`stury synth` produces deterministic rows across parallel order-preserving morsels from a JSON Schema, a sampled file, or a privacy-aware `STSP` sketch profile:

```sh
# Generate from a JSON Schema (identical output across --threads)
stury synth --schema user.schema.json --rows 1000 --seed 42 --threads 4 -o users.ndjson

# Extract a privacy-aware STSP sketch profile, then generate rows from it
stury synth --sample events.ndjson --emit-sketch events.stsp
stury synth --sketch events.stsp --rows 500 --to csv -o synth.csv
```

Privacy defaults: `--emit-sketch` omits raw numeric quantile samples and string category values by default. Pass `--include-kll` or `--include-categories` explicitly only when you intend to embed them (both warn on stderr).

Resource guardrails include `--max-rows`, `--max-output-bytes`, `--max-depth`, `--max-array-len`, `--max-map-entries`, `--max-string-len`, `--max-pattern-steps`, `--max-ref-expansions`, and `--fallback-pattern STR`.

## See also

- [Using stury with AI Agents](../agent-skill.md)
- [Using stury as an MCP server](mcp.md) (`stury_outline`)
- [CLI reference](../cli.md)
