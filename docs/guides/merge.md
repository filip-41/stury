# 3-way structural merging and Git merge driver

Line-based `git merge` only sees lines of text, not structure. On config and data files, that leads to unnecessary conflicts whenever two branches touch adjacent keys, reformat indentation, or reorder object members. Worse, a line-based merge can succeed silently while producing broken syntax (such as a missing comma in JSON or duplicate keys in YAML).

`stury merge BASE OURS THEIRS` parses all three revisions into structured trees, finds what changed on each branch relative to `BASE`, and applies non-conflicting edits from `THEIRS` onto `OURS`. Untouched lines in `OURS` stay byte-for-byte identical, including comments, indentation, key order, UTF-8 BOM, UTF-16 encoding, and CRLF line endings.

## A clean 3-way merge with comments intact

Suppose `base.yaml` holds a service configuration, `ours.yaml` bumps `replicas` with an updated inline comment, and `theirs.yaml` adjusts the immediately adjacent `timeout_ms` and `log_level` fields:

**`base.yaml`**

```yaml
# Billing service configuration
service:
  name: billing
  replicas: 2 # baseline count
  timeout_ms: 500
  log_level: info
```

**`ours.yaml`**

```yaml
# Billing service configuration
service:
  name: billing
  replicas: 4 # bumped for Q4 load
  timeout_ms: 500
  log_level: info
```

**`theirs.yaml`**

```yaml
# Billing service configuration
service:
  name: billing
  replicas: 2 # baseline count
  timeout_ms: 1000
  log_level: debug
```

Because `replicas` and `timeout_ms` are on adjacent lines, line-based `git merge` flags a conflict. `stury merge` sees edits to three distinct keys and merges them cleanly:

```sh
stury merge base.yaml ours.yaml theirs.yaml
```

```yaml
# Billing service configuration
service:
  name: billing
  replicas: 4 # bumped for Q4 load
  timeout_ms: 1000
  log_level: debug
```

Reordered keys work the same way. If `ours.jsonc` moves `"port"` to the top of an object with a comment while `theirs.jsonc` flips `"tls"` to `true`:

```jsonc
// ours.jsonc
{
  // Network settings
  "port": 9000, // moved port up and updated it
  "host": "localhost",
  "tls": false
}
```

`stury merge base.jsonc ours.jsonc theirs.jsonc` keeps `ours.jsonc`'s key order and comments while bringing in `"tls": true`:

```jsonc
{
  // Network settings
  "port": 9000, // moved port up and updated it
  "host": "localhost",
  "tls": true
}
```

## Merging arrays of objects by key (`--key`)

When both branches modify an ordinary array (such as a list of tags or a list of container definitions), `stury merge` refuses to guess by array index and reports a `concurrent-array-edit` conflict. Positional merging is fragile whenever items are inserted, deleted, or reordered.

For arrays of objects that share a unique scalar identifier (like Kubernetes `containers`, `env`, or service lists), pass `--key FIELD` to match elements by that field instead of by index.

Here, `k_base.yaml` defines two containers. `k_ours.yaml` updates `api`'s image and appends a `metrics` sidecar. `k_theirs.yaml` bumps `api`'s CPU limit, patches `worker`'s image, and appends a `proxy` sidecar:

**`k_base.yaml`**

```yaml
# Deployment containers
containers:
  - name: api
    image: app/api:1.4.0
    cpu: "500m"
  - name: worker
    image: app/worker:1.4.0
    cpu: "250m"
```

**`k_ours.yaml`**

```yaml
# Deployment containers
containers:
  - name: api
    image: app/api:1.5.0
    cpu: "500m"
  - name: worker
    image: app/worker:1.4.0
    cpu: "250m"
  - name: metrics
    image: prom/exporter:0.9
    cpu: "100m"
```

**`k_theirs.yaml`**

```yaml
# Deployment containers
containers:
  - name: api
    image: app/api:1.4.0
    cpu: "750m"
  - name: worker
    image: app/worker:1.4.1
    cpu: "250m"
  - name: proxy
    image: envoyproxy/envoy:v1.31
    cpu: "200m"
```

Merge with `--key name`:

```sh
stury merge --key name k_base.yaml k_ours.yaml k_theirs.yaml
```

```yaml
# Deployment containers
containers:
  - name: api
    image: app/api:1.5.0
    cpu: "750m"
  - name: worker
    image: app/worker:1.4.1
    cpu: "250m"
  - name: metrics
    image: prom/exporter:0.9
    cpu: "100m"
  -
    name: proxy
    image: envoyproxy/envoy:v1.31
    cpu: 200m
```

The `api` container gets both the image bump from `ours` and the CPU update from `theirs`, `worker` takes `theirs`'s image bump, and both new sidecars are preserved.

`--key` accepts a single key field name in `stury merge`. Every element of the array must contain a unique scalar value for that field for keyed matching to activate; otherwise `stury` falls back to ordered array comparison.

## Conflict kinds and diagnostics

When both branches make incompatible changes, `stury merge` classifies each conflict into one of five kinds, reports the RFC 6901 JSON Pointer path to stderr, and exits `1`:

| CLI stderr label | Structured kind (MCP) | Meaning |
| --- | --- | --- |
| `modify/modify` | `ModifyModify` | Both `ours` and `theirs` changed the same value to different values. |
| `delete/modify` | `DeleteModify` | One branch deleted a key or keyed item while the other modified it. |
| `add/add` | `AddAdd` | Both branches added the same key or keyed item with different values. |
| `type-change` | `TypeChange` | One or both branches changed a node's type incompatibly (for example string to integer). |
| `concurrent-array-edit` | `ArrayConcurrentEdit` | Both branches edited an unkeyed array concurrently (pass `--key` for keyed object arrays). |

Each conflict prints its path, kind, explanation, and the JSON values present in `base`, `ours`, and `theirs` to stderr:

```text
stury: conflict at /port (modify/modify): both ours and theirs modified "/port" to different values
  base:   8080
  ours:   9000
  theirs: 9090
stury: conflict at /mode (type-change): conflicting structural type change at "/mode"
  base:   "fast"
  ours:   42
  theirs: "safe"
stury: conflict at /feature (add/add): both ours and theirs added "/feature" with different values
  ours:   true
  theirs: false
stury: conflict at /tags (concurrent-array-edit): concurrent edits to ordered array at "/tags" (configure array_key for keyed merge)
  base:   ["a","b"]
  ours:   ["a","b","c"]
  theirs: ["a","b","d"]
stury: conflict at /deprecated (delete/modify): ours deleted "/deprecated" while theirs modified it
  base:   "old"
  theirs: "still-used"
```

## Conflict strategies and marker flags

By default, `stury merge` uses `--strategy strict`: if any conflict exists, it writes diagnostics to stderr, prints no merged document to stdout, leaves `OURS` untouched when `-i` is used, and exits `1`.

| Flag | Behavior on conflict | Exit code on conflict |
| --- | --- | :---: |
| `--strategy strict` *(default, alias `fail`)* | Report conflicts to stderr; do not write output or overwrite `OURS` | `1` |
| `--strategy ours` or `--ours` | Keep `OURS` on conflicts; apply non-conflicting edits from `THEIRS` | `0` |
| `--strategy theirs` or `--theirs` | Take `THEIRS` on conflicts; keep non-conflicting edits from `OURS` | `0` |
| `--strategy conflict-markers` *(alias `markers`)* | Merge clean fields; emit Git-style conflict markers around conflicts (text config/markup formats only) | `1` |

`--ours` and `--theirs` are mutually exclusive and override `--strategy` if both are supplied. Use `-i` / `--in-place` to overwrite `OURS` atomically, or `-o FILE` / `--output FILE` to write to a separate path.

### Customizing conflict markers

When using `--strategy conflict-markers` (or `--git`), you can include the base section and customize labels or marker width:

- `--diff3` adds the `||||||| base` section between `ours` and `theirs`.
- `--base-label LABEL`, `--ours-label LABEL`, and `--theirs-label LABEL` replace the default `base`, `ours`, and `theirs` labels.
- `--marker-size N` sets the repeat count of `<`, `|`, `=`, and `>` characters (`1..=64`, default `7`).

For example, suppose `m_ours.yaml` changed `host` to `prod-a.internal` and `retries` to `5`, while `m_theirs.yaml` changed `host` to `prod-b.internal` and `port` to `9090`:

```sh
stury merge --strategy conflict-markers --diff3 \
  --base-label ancestor --ours-label main --theirs-label release \
  m_base.yaml m_ours.yaml m_theirs.yaml
```

Only the conflicting `/host` line gets wrapped in markers (with its JSON Pointer shown in the header), while `port: 9090` and `retries: 5` merge cleanly around it:

```yaml
# App settings
<<<<<<< main (/host)
host: prod-a.internal
||||||| ancestor
host: base.internal
=======
host: prod-b.internal
>>>>>>> release
port: 9090
retries: 5
```

## Setting up stury as a Git merge driver

`stury merge --git` adapts `stury merge` to Git's custom merge driver contract:

1. Defaults the conflict strategy to `conflict-markers` (instead of `strict`), while still honoring explicit `--ours` or `--theirs`.
2. Writes the merged result (or conflict-marked file) atomically in-place to `OURS` (`%A`).
3. Exits `0` on a clean merge and `1` when conflicts remain, which tells Git to stop and mark the file conflicted for manual resolution.

### Recommended: `stury merge --install-git`

Use `--install-git` to configure the Git merge driver and attributes block automatically (writes to local `.git/info/attributes` by default; pass `--dry-run` first to preview):

```sh
# Preview planned git config and attributes changes
stury merge --install-git --dry-run

# Install locally for this repository
stury merge --install-git

# Or install globally / write tracked .gitattributes / opt in to XML or Lua
stury merge --install-git --global
stury merge --install-git --repo-attributes --enable-xml --enable-lua
stury merge --install-git --formats yaml,toml,json --driver-name stury-cfg

# Remove the managed configuration later
stury merge --uninstall-git
```

### Manual setup

If you prefer editing Git configuration directly:

#### 1. Define the driver in `.gitconfig`

Add a `[merge "..."]` section to `~/.gitconfig` (or `.git/config` for a single repository):

```ini
[merge "stury"]
  name = stury structural 3-way merge
  driver = stury merge --git --marker-size %L %O %A %B
```

If you run Git 2.44 or newer and prefer `diff3` conflict blocks with branch names in the marker headers, pass Git's `%S` (base), `%X` (ours), and `%Y` (theirs) placeholders:

```ini
[merge "stury"]
  name = stury structural 3-way merge (diff3)
  driver = stury merge --git --diff3 --marker-size %L --base-label %S --ours-label %X --theirs-label %Y %O %A %B
```

You can also register a dedicated driver with `--key` for files containing keyed object lists, such as Kubernetes manifests:

```ini
[merge "stury-k8s"]
  name = stury keyed YAML merge by name
  driver = stury merge --git --from yaml --key name --marker-size %L %O %A %B
```

#### 2. Assign file patterns in `.gitattributes`

Commit a `.gitattributes` file at the root of your repository mapping extensions or paths to your drivers:

```gitattributes
*.json        merge=stury
*.jsonc       merge=stury
*.json5       merge=stury
*.yaml        merge=stury
*.yml         merge=stury
*.toml        merge=stury
*.hcl         merge=stury
*.tf          merge=stury
*.xml         merge=stury
*.textproto   merge=stury
*.txtpb       merge=stury
*.pbtxt       merge=stury
k8s/**/*.yaml merge=stury-k8s
```

Git invokes merge drivers with extensionless temporary files (such as `.merge_file_a1b2c3`) for `%O`, `%A`, and `%B`. `stury` inspects file contents to detect YAML, JSON, JSONC, TOML, XML, and other formats automatically. For formats whose short files can look ambiguous without an extension (like `.env`, `.ini`, or `.properties`), create a driver entry with an explicit `--from dotenv` or `--from ini` flag.

Because `.git/config` is local to each clone, teammates who do not have the `[merge "stury"]` section configured simply fall back to Git's default text merge until they add it.

## Guardrails and limits

`stury merge` stops instead of silently corrupting structured files when it hits unsafe cases:

### Duplicate-key guard

If `BASE`, `OURS`, `THEIRS`, or the merged result contains duplicate keys in any object or mapping, `stury merge` aborts with exit code `5`:

```text
stury: duplicate-key guard refused merge: duplicate key "a" at "" in ours
```

### YAML anchors, aliases, and `<<` merge keys

Editing a YAML anchor (`&defaults`), alias (`*defaults`), or `<<` merge key during a 3-way merge risks silently unsharing or altering other sections that reference the same anchor. If concurrent edits overlap an anchored or aliased subtree, `stury merge` refuses with exit code `5`:

```text
stury: YAML anchor guard refused merge at "/defaults/retries": concurrent edit touches a YAML anchor, alias, or merge-key subtree
```

### Format support, compression, and limits

Formatting-preserving merges and `--strategy conflict-markers` work on text config and markup formats: JSON, JSONC, JSON5, YAML, TOML, HCL, XML, INI, Dotenv, Properties, Lua, and Textproto. Formats without formatting-preserving merging (CBOR, MessagePack, NDJSON, RFC 7464, and HTML) fall back to semantic value merging, supporting `strict`, `--ours`, and `--theirs`, while rejecting `--strategy conflict-markers` with exit code `2`. Tabular and columnar formats (CSV, TSV, Parquet, Arrow, `.sty`, XLSX, ODS) are not supported by `stury merge`.

In-place `-i` refuses compressed inputs (such as `.yaml.gz` or `.json.zst`) with exit code `2` so a compressed file is not overwritten with uncompressed bytes; write to a new file with `-o FILE` instead (and avoid registering compressed patterns like `*.gz` in `.gitattributes` for a Git merge driver). You can also bound nesting and input sizes with `--max-depth N` and `--max-memory BYTES`.

## See also

- [Lossless config, markup, and spreadsheet editing](./lossless-editing.md)
- [Using stury as an MCP server](./mcp.md)
- [Validating configs and enforcing rules in CI](./ci-and-validation.md)
- [CLI reference: `diff` & `merge`](../cli.md#diff--merge)
