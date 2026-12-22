// Sidebar examples. `files` lists files copied from docs/demo/files (optionally under `base`).
// A `#` line becomes a note above the output of the command that follows it.

export const EXAMPLES = [
  {
    id: 'services',
    group: 'Start here',
    title: 'Validate YAML, fix losslessly, join with CSV',
    files: ['services.yaml', 'owners.csv', 'service.schema.json'],
    script: `# 1. Catch a schema bug in YAML with exact file:line:col and a snippet.
stury check --schema service.schema.json services.yaml

# 2. Fix it losslessly with a jq filter: comments and layout stay untouched.
stury edit '.services[].replicas |= tonumber' services.yaml > fixed.yaml

# 3. Verify only one value changed (inspect fixed.yaml below to see every comment kept).
stury diff services.yaml fixed.yaml

# 4. Join the fixed YAML to a CSV table with SQL + ~jq(...) and render Markdown.
stury --sql --to markdown "SELECT o.owner, COUNT(*) AS services, SUM(s.replicas) AS replicas
    FROM ~jq('.services[]') AS s JOIN 'owners.csv' AS o ON o.team = s.team
    GROUP BY o.owner ORDER BY replicas DESC" fixed.yaml`,
  },

  {
    id: 'jq',
    group: 'Query',
    title: 'jq across JSON, YAML and CSV',
    files: ['countries.json', 'services.yaml', 'cities.csv'],
    script: `# Full jq 1.8.2 filter language on JSON.
stury '.countries[] | select(.code == "NO")' countries.json

# The same filter language reads YAML; -r prints strings raw.
stury -r '.services[] | select(.team == "core") | .name' services.yaml

# Each CSV row is an object keyed by the header; --infer types numbers and booleans.
stury --infer -c 'select(.population > 500000) | {city, population}' cities.csv`,
  },
  {
    id: 'sql',
    group: 'Query',
    title: 'SQL, JSONPath and composed queries',
    files: ['cities.csv', 'countries.json', 'page.html'],
    script: `# Stateless --sql over CSV; input is the file on the command line.
stury --sql --infer --to table "SELECT country, COUNT(*) AS cities, SUM(population) AS population
    FROM input GROUP BY country ORDER BY population DESC" cities.csv

# Compose languages: ~jq(...) extracts rows from nested JSON for a SQL JOIN with CSV.
stury --sql --infer --to table "SELECT n.name, SUM(c.population) AS population
    FROM ~jq('.countries[]') AS n JOIN 'cities.csv' AS c ON c.country = n.code
    GROUP BY n.name ORDER BY population DESC" countries.json

# Embed ~sql(...) inside a jq pipeline, or ~css(...) inside SQL.
stury -s -r --infer '~sql("SELECT country, SUM(population) AS pop FROM input GROUP BY country ORDER BY pop DESC") | "\\(.country): \\(.pop)"' cities.csv
stury --sql --to table "SELECT * FROM ~css('a.story')" page.html

# RFC 9535 JSONPath is another built-in query language.
stury --jsonpath '$.countries[?@.code == "NO"].name' countries.json`,
  },
  {
    id: 'sq',
    group: 'Query',
    title: 'Stury Query (sq): query, update and check',
    files: ['services.yaml', 'owners.csv', 'server.toml'],
    script: `# Query YAML, join with CSV, and read YAML inline comments (.@comment_inline) into a table.
stury --sq --with owners=owners.csv --to table '
  for s in input.services {
    join o in sources.owners on s.team == o.team
    yield { s.name, o.owner, replicas: try_int(s.replicas) ?? 0, note: first(s.name.@comment_inline) ?? "" }
  }' services.yaml

# Lossless update block: set a value and insert a sibling key while keeping comments & timestamps.
stury edit --sq 'set input.server.port = 9090; insert tls = true after input.server.port' server.toml

# Declarative assertions and warnings with exact file:line:col provenance.
stury check --sq '
  assert on input.server.port: input.server.port < 1024 else "privileged port expected"
  warn on input.server.host: not ends_with(input.server.host, ".example") else "placeholder host"
' server.toml

# Embed ~sq{...} directly inside a jq pipeline.
stury -c '.services | ~sq{ for s in input where s.team == "core" { yield s.name } }' services.yaml`,
  },
  {
    id: 'peg',
    group: 'Query',
    title: 'Inline ~peg grammars for custom text',
    files: ['server.toml'],
    script: `# Parse an ad-hoc block config into typed JSON with an inline ~peg{...} grammar.
stury -n --sq '
  let g = ~peg{
    %skip := [ \\t\\r\\n]+
    block <- { name: ident, "{" rules: @[ stmt* ] "}" } !.
    stmt  <- { key: ident, val: ([0-9]+ :int / [^\\s;]+), ";" }
    ident := [a-z_]+
  };
  parse("server { listen 8080; upstream api:9000; }", g)
'

# Typed coercions (:int, :bool, :null) backtrack cleanly to the next choice on mismatch.
stury -n -c --sq '
  let g = ~peg{
    %skip := [ \\t]+
    items <- @[ item+ ] !.
    item  <- tok :int / tok :bool / tok :null / tok
    tok   := [^\\s]+
  };
  parse("42 on ~ 42px offline", g)
'

# Run a ~peg grammar over raw file text (-R -s) and keep line provenance via loc().
stury -R -s -c --sq '
  let g = ~peg{
    %skip := ([ \\t\\r\\n] / "#" [^\\n]* / "[" [^\\n]*)+
    file  <- @[ pair* ] !.
    pair  <- { key: [a-z_]+, "=", val: [^\\n#]+ }
  };
  for p in parse(raw(input), g)[*] { yield { key: p.key, val: trim(p.val), line: loc(p).line } }
' server.toml`,
  },
  {
    id: 'with',
    group: 'Query',
    title: 'Multi-file joins and extra jq builtins',
    files: ['services.yaml', 'owners.csv'],
    script: `# --with binds a second file to a variable; hash_join pairs rows by key.
stury --with o=owners.csv -c '.services[] | hash_join($o; .team; .team) | {name: .[0].name, owner: .[1].owner}' services.yaml

# Builtins beyond jq cover statistics, joins, sets, pivots, digests, URLs and IPs.
stury -c '[.services[].replicas | tonumber] | {avg: avg, median: median}' services.yaml`,
  },
  {
    id: 'css',
    group: 'Query',
    title: 'CSS selectors over HTML',
    files: ['page.html'],
    script: `# css(selector) selects elements, .&name reads an attribute, and --where locates it.
stury --where 'css("a.story") | .&href' page.html

# Extract links directly into a Markdown table.
stury --to markdown 'css("li a") | {text: ., href: .&href}' page.html`,
  },
  {
    id: 'xml',
    group: 'Query',
    title: 'XML attributes and namespaces',
    files: ['feed.xml'],
    script: `# Read XML attributes with .&name and element namespaces with .@namespace.
stury -c '.feed.entry | {id: .&id, ns: .@namespace, title}' feed.xml

# Convert XML values to YAML; attributes and namespaces live as facts beside the values.
stury --to yaml . feed.xml`,
  },
  {
    id: 'facts',
    group: 'Query',
    title: 'Comments, types, positions and plans',
    files: ['server.toml', 'countries.json'],
    script: `# Read format facts: .@tag is TOML's datetime type, .@comment_inline holds inline comments.
stury -c '.server | {port, started: (.started | .@tag), note: (.host | .@comment_inline)}' server.toml

# --where prints the exact source file:line:col for every answer.
stury --where '.server.port' server.toml

# --explain shows the demand-driven query plan (direct zero-DOM projection here).
stury --explain -c '{code: .countries[0].code}' countries.json`,
  },

  {
    id: 'toml-yaml',
    group: 'Convert',
    title: 'TOML to YAML, comments kept',
    files: ['server.toml'],
    script: `# Comments and datetime types cross natively from TOML to YAML.
stury --to yaml . server.toml

# JSON holds neither; --facts reports exactly what was dropped.
stury fmt --to json --facts server.toml`,
  },
  {
    id: 'columnar',
    group: 'Convert',
    title: 'CSV, Apache Parquet and Arrow IPC',
    files: ['cities.csv'],
    script: `# Convert CSV to Apache Parquet and query the Parquet bytes with SQL.
stury fmt --infer --to parquet cities.csv | stury --from parquet --sql --to table "SELECT country, SUM(population) AS population FROM input GROUP BY country ORDER BY population DESC"

# Round-trip through Apache Arrow IPC stream framing.
stury fmt --infer --to arrow cities.csv | stury --from arrow -c .`,
  },
  {
    id: 'spreadsheets',
    group: 'Convert',
    title: 'Excel (XLSX) and OpenDocument (ODS)',
    files: ['cities.csv'],
    script: `# Write an Excel .xlsx workbook, then query it directly with SQL.
stury fmt --infer --to xlsx cities.csv > cities.xlsx
stury --sql --to table "SELECT country, SUM(population) AS population FROM input GROUP BY country ORDER BY population DESC" cities.xlsx

# Round-trip through OpenDocument Spreadsheet (.ods).
stury fmt --infer --to ods cities.csv | stury --from ods -c .`,
  },
  {
    id: 'binary',
    group: 'Convert',
    title: 'MessagePack, CBOR and JSON5',
    files: ['old.json', 'app.json5'],
    script: `# Binary output displays as a hex dump with its byte size (old.json is 60 bytes).
stury fmt --to msgpack old.json

# Convert to CBOR and back to JSON through a pipe.
stury fmt --to cbor old.json | stury --from cbor -c .

# Normalize JSON5 (comments, unquoted keys, hex literals, trailing commas) to strict JSON.
stury fmt --from json5 --to json app.json5`,
  },
  {
    id: 'bstury',
    group: 'Convert',
    title: 'Lossless .bstury binary container',
    files: ['server.toml', 'cities.csv'],
    script: `# Pack TOML into a lossless .bstury container with per-stream zstd compression.
stury fmt --to bstury --compress zstd server.toml > server.bstury

# Inspect container metadata, origin format, and preserved facts without decoding.
stury inspect server.bstury

# Restore the original format verbatim (comments, styles, and native timestamp intact).
stury fmt server.bstury

# Pack tabular CSV into columnar .bstury and query it directly with SQL.
stury fmt --infer --to bstury --compress zstd cities.csv > cities.bstury
stury --sql --to table "SELECT country, SUM(population) AS population FROM input GROUP BY country ORDER BY population DESC" cities.bstury`,
  },

  {
    id: 'edit-yaml',
    group: 'Edit & Format',
    title: 'Edit YAML and keep comments',
    files: ['deploy.yaml'],
    script: `# Only changed values are rewritten; untouched bytes and comments copy verbatim.
stury edit '.replicas = 5 | .ports += [8443]' deploy.yaml

# --diff previews the semantic changes without printing the whole file.
stury edit --diff '.replicas = 5 | .ports += [8443]' deploy.yaml

# -i edits in place. Inspect the diff under Files written and click Apply to update the tab.
stury edit -i '.image = "web:1.5"' deploy.yaml`,
  },
  {
    id: 'edit-jsonc',
    group: 'Edit & Format',
    title: 'Edit JSONC and apply Merge Patch',
    files: ['config.jsonc', 'old.json'],
    script: `# Comments stay intact and appended items match the array's formatting.
stury edit '.port = 9090 | .hosts += ["c"]' config.jsonc

# Apply an RFC 7396 JSON Merge Patch (null removes a key).
stury -n '{"port": 9090, "debug": null}' > merge.json
stury edit --merge-patch merge.json old.json`,
  },
  {
    id: 'edit-html',
    group: 'Edit & Format',
    title: 'Edit HTML attributes with CSS',
    files: ['page.html'],
    script: `# Target attributes with CSS selectors; unclosed <li> tags stay exactly as written.
stury edit '(css("a.ad") | .&href) = "/sale"' page.html

# Preview the single attribute change.
stury edit --diff '(css("a.ad") | .&href) = "/sale"' page.html`,
  },
  {
    id: 'config-formats',
    group: 'Edit & Format',
    title: 'Edit Java .properties and data-only Lua',
    files: ['server.toml'],
    script: `# Lossless edit on Java .properties (bare keys, ':' separators, and '!' comments stay intact).
stury -n -r '"! app config\\nserver.host : localhost\\nflag"' > app.properties
stury edit --from properties '.flag = "yes"' app.properties

# Query, format, and surgically edit data-only Lua 5.4 tables without --reflow.
stury -n -r '"-- config\\nreturn {\\n  host = '\''localhost'\'',\\n  port = 8080,\\n}"' > config.lua
stury edit --from lua '.port = 9090 | .tls = true' config.lua

# Convert TOML directly to a data-only Lua config table.
stury fmt --to lua server.toml`,
  },
  {
    id: 'fmt',
    group: 'Edit & Format',
    title: 'Format, sort keys and check style',
    files: ['old.json'],
    script: `# Pretty-print with sorted keys (-S).
stury fmt -S old.json

# Unified diff for CI formatting checks (--diff).
stury fmt -S --diff old.json`,
  },

  {
    id: 'check',
    group: 'Check & Schemas',
    title: 'JSON Schema, CI reports and redaction',
    files: ['users.ndjson', 'user.schema.json'],
    script: `# Validate every NDJSON record against JSON Schema with exact line and column.
stury check --schema user.schema.json users.ndjson

# Emit GitHub Actions annotations.
stury check --report github --schema user.schema.json users.ndjson

# Emit structured JSON report with sensitive paths redacted.
stury check --schema user.schema.json --report json --redact /name users.ndjson`,
  },
  {
    id: 'ddl-xsd',
    group: 'Check & Schemas',
    title: 'SQL DDL and XML XSD schemas',
    files: ['users.ndjson', 'users.sql', 'order.xml', 'order.xsd'],
    script: `# Validate JSON/NDJSON records directly against a SQL CREATE TABLE DDL.
stury check --schema users.sql users.ndjson

# Validate XML elements and attributes against an XML Schema (XSD).
stury check --schema order.xsd order.xml`,
  },
  {
    id: 'project-ci',
    group: 'Check & Schemas',
    title: 'Project config (stury.toml) and baselines',
    base: 'project/',
    files: ['stury.toml', 'deploy/web.yaml', 'deploy/worker.yaml', 'schemas/deploy.schema.json'],
    script: `# Validate stury.toml, then check the project tree using its [[rules]].
stury config --check
stury check .

# Snapshot existing findings into a line-independent baseline so CI only fails on new issues.
stury check --update-baseline .stury-baseline.json .
stury check --baseline .stury-baseline.json .`,
  },
  {
    id: 'check-filter',
    group: 'Check & Schemas',
    title: 'Check filters, sample data and codegen',
    files: ['user.schema.json'],
    script: `# Catch typos in jq filters against a schema before any data exists.
stury check --filter '.nmae' --schema user.schema.json

# Generate valid and invalid test fixtures straight from the schema.
stury schema sample --count 3 --seed 1 user.schema.json
stury schema sample --invalid --count 2 --seed 1 user.schema.json | stury check --schema user.schema.json --from ndjson

# Generate Odin model structs with validation tags from the schema.
stury schema odin --package models user.schema.json`,
  },
  {
    id: 'infer',
    group: 'Check & Schemas',
    title: 'Infer a schema from data',
    files: ['users.ndjson'],
    script: `# Infer a JSON Schema with observed value bounds (--ranges) that every record satisfies.
stury schema infer --ranges users.ndjson`,
  },
  {
    id: 'bad-records',
    group: 'Check & Schemas',
    title: 'Strict input, bad records and quarantine',
    files: ['events.ndjson'],
    script: `# Input is strict by default and stops at the malformed record with a caret snippet.
stury -c '.id' events.ndjson

# --skip-bad reports bad records and continues (exit 5 signals skipped records).
stury --skip-bad -c '.id' events.ndjson

# --quarantine saves every failed record and its diagnostic to a sidecar JSONL file.
stury --skip-bad --quarantine bad.jsonl -c '.id' events.ndjson 2>/dev/null`,
  },

  {
    id: 'diff',
    group: 'Compare',
    title: 'Cross-format diff and shape drift',
    files: ['old.json', 'new.json'],
    script: `# Convert new.json to YAML and compare values across formats.
stury --to yaml . new.json > new.yaml
stury diff old.json new.yaml

# Compare inferred shapes without a schema to detect breaking type or field drift.
stury diff --shape old.json new.json`,
  },
  {
    id: 'patch',
    group: 'Compare',
    title: 'RFC 6902 JSON Patch',
    files: ['old.json', 'new.json'],
    script: `# Generate an RFC 6902 JSON Patch between two documents.
stury diff --emit-patch old.json new.json
stury diff --emit-patch old.json new.json > change.patch

# Apply the patch back to old.json to produce new.json.
stury edit --patch change.patch old.json`,
  },
  {
    id: 'schema-diff',
    group: 'Compare',
    title: 'Schema compatibility prover',
    files: ['v1.schema.json', 'v2.schema.json'],
    script: `# Prove whether every value accepted by v1 still passes v2, or print a counterexample.
stury schema diff --compat backward v1.schema.json v2.schema.json`,
  },
];
