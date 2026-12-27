# Getting started with `sq`

This five-minute tour walks through `sq` (`stury`'s query, validation, and lossless update language) with runnable commands across JSON, YAML, TOML, XML, CSV, and NDJSON. All file examples use the sample files in [playground/files/](../../playground/files/).

Pass `--sq` on the CLI to run inline `sq` expressions, load a `.sq` file with `-f`, or set `query_lang = "sq"` under `[defaults]` in `stury.toml` to make `sq` your default.

---

## 1. JSON: paths, defaults, and sequence auto-mapping

In `sq`, the current document is bound to `input`. Read fields with `.field`, provide fallbacks for `null` or missing (`absent`) values with `??`, and transform values with prefix calls (`lower(trim(s))`).

```sh
# Read a nested field with a fallback default
echo '{"user": {"name": "  Ada  ", "role": null}}' \
  | stury --sq '{ name: lower(trim(input.user.name)), role: input.user.role ?? "member" }'
# {
#   "name": "ada",
#   "role": "member"
# }
```

Project an array into a lazy sequence with `[*]`. Single-value functions automatically map over each element of a sequence, while aggregates consume the whole sequence:

```sh
# Map trim() and upper() over elements, then collect into an array
echo '{"tags": [" api ", " core", "web "]}' \
  | stury --sq '[upper(trim(input.tags[*]))]'
# [
#   "API",
#   "CORE",
#   "WEB"
# ]

# Reduce a sequence with aggregates
echo '{"prices": [12, 25, 8, 15]}' \
  | stury --sq '{ n: count(input.prices[*]), total: sum(input.prices[*]), avg: avg(input.prices[*]) }'
# {
#   "n": 4,
#   "total": 60,
#   "avg": 15
# }
```

---

## 2. YAML: `for` queries, ordering, and comments

[playground/files/services.yaml](../../playground/files/services.yaml) includes comments alongside service definitions. A `for` block filters rows, binds intermediates with `let`, sorts with `order by`, and emits results with `yield`:

```sh
stury --sq -c '
  for s in input.services {
    let r = try_int(s.replicas) ?? 0
    where r >= 2
    order by r desc, s.name asc
    yield { s.name, s.team, replicas: r, note: first(s.name.@comment_inline) ?? null }
  }
' playground/files/services.yaml
# {"name":"worker","team":"data","replicas":4,"note":null}
# {"name":"api","team":"core","replicas":3,"note":null}
# {"name":"web","team":"core","replicas":2,"note":"# behind the CDN"}
```

A few things to notice here:

- `try_int(s.replicas)` turns `"4"` into `4` (returning `absent` on non-integers instead of failing), and `?? 0` supplies a fallback.
- `.@comment_inline` reads YAML inline comments directly off the node.
- Both `for` and `group` allow a header `where <cond>` right before `{` (such as `for s in input.services where s.team == "core" { ... }`), and also accept `where` clauses inside `{ ... }` after `let` or `left_join`.

---

## 3. TOML: lossless edits, `doc update`, and declarative checks

[playground/files/server.toml](../../playground/files/server.toml) holds a `[server]` table with a comment, a port, and an RFC 3339 timestamp:

```sh
# Validate rules with stury check --sq (check { ... } is optional under check --sq)
stury check --sq '
  assert on input.server.port: input.server.port > 0 and input.server.port < 65536 else "port out of range"
  warn on input.server.host: not ends_with(input.server.host, ".example") else "placeholder host"
' playground/files/server.toml

# Preview a lossless edit (update { ... } is optional under edit --sq; comments stay intact)
stury edit --sq --diff '
  set input.server.port = 9090
  insert tls = true after input.server.port
' playground/files/server.toml

# Run an in-memory update inside a query
stury --sq 'input update { set input.port = 9090 }' playground/files/old.json
```

Pass `-i` / `--in-place` on `stury edit --sq` to write the edit back to disk atomically. Plain boolean checks (like `stury check --sq 'input.server.port > 0' ...`) and shape-only checks (`shape ... input: ...;`) also work without an explicit `check { ... }` block.

---

## 4. XML: attributes and element text

Read XML attributes with `.&attr` and element text with `text()`:

```sh
stury --sq -c '
  for item in input.order.item {
    yield {
      order_id: input.order.&id,
      sku: item.&sku,
      qty: try_int(text(item)) ?? 0,
      valid_qty: present(try_int(text(item))),
    }
  }
' playground/files/order.xml
# {"order_id":"42","sku":"A1","qty":3,"valid_qty":true}
# {"order_id":"42","sku":"B2","qty":0,"valid_qty":false}
```

---

## 5. CSV: `input` vs `inputs`, grouping, windows, and joins

On tabular formats (CSV, TSV, Parquet, Arrow, and spreadsheets), `input` is the array of row objects and `inputs` is the row sequence for streaming queries. On record-oriented formats (NDJSON, RFC 7464 JSON-seq, multi-doc YAML), `input` evaluates once per record while `inputs` streams all records without needing `-s`. CSV infers numbers and booleans automatically (pass `--all-strings` to keep every cell as a string).

```sh
# Filter CSV rows (input is the array of row objects)
stury --sq -c 'for c in input where c.population >= 500000 { yield { c.city, c.population } }' \
  playground/files/cities.csv
# {"city":"Oslo","population":709000}
# {"city":"Stockholm","population":984000}

# Group across inputs and render an aligned table (or --to markdown)
stury --sq --to table '
  group c in inputs by country = c.country into rows {
    order by sum(rows[*].population) desc
    yield {
      country,
      cities: count(rows),
      total_pop: sum(rows[*].population),
      largest: max(rows[*].population),
    }
  }
' playground/files/cities.csv

# Rank rows with over (...) window functions
stury --sq -c '
  for c in inputs {
    yield {
      c.country,
      c.city,
      rank: row_number() over (partition by c.country order by c.population desc),
    }
  }
' playground/files/cities.csv
# {"country":"NO","city":"Oslo","rank":1}
# {"country":"NO","city":"Bergen","rank":2}
# {"country":"SE","city":"Stockholm","rank":1}
```

Join any document against another file with `--with` (`join`, `left_join`, `right_join`, `full_join`, `semi_join`, `anti_join`):

```sh
stury --sq -c --with owners=playground/files/owners.csv '
  for s in input.services {
    left_join o in sources.owners on s.team == o.team
    yield { service: s.name, team: s.team, owner: o.owner ?? "unassigned" }
  }
' playground/files/services.yaml
```

---

## 6. NDJSON: streaming log analysis

[playground/files/access.ndjson](../../playground/files/access.ndjson) contains one JSON object per line. Queries over `input` run line by line, while `inputs` aggregates across the whole stream:

```sh
# Parse URLs and classify IP addresses per record
stury --sq -c '
  let u = parse_url(input.url);
  { path: u.path, ms: input.ms, ip_class: ip_class(input.ip) }
' playground/files/access.ndjson
# {"path":"/cart","ms":120,"ip_class":"private"}
# {"path":"/home","ms":80,"ip_class":"global"}
# {"path":"/cart","ms":340,"ip_class":"private"}

# Compute p95 latency per path across the stream
stury --sq -c '
  group r in inputs by path = parse_url(r.url).path into rows {
    order by path
    yield {
      path,
      requests: count(rows),
      avg_ms: round(avg(rows[*].ms), 1),
      p95_ms: percentile(rows[*].ms, 0.95),
    }
  }
' playground/files/access.ndjson
# {"path":"/cart","requests":2,"avg_ms":230,"p95_ms":329}
# {"path":"/home","requests":1,"avg_ms":80,"p95_ms":80}
```

---

## 7. Saving programs in `.sq` files

For multi-line scripts, save your program in a `.sq` file. Passing a `.sq` file to `-f` picks `sq` automatically without needing `--sq`. You can also organize helpers with `import "helpers.sq" as h` and built-in modules like `import "std/net" as net`:

```sq
# report.sq
shape Service {
  name: string,
  team: string,
  replicas: int | string,
  ...
}

shape ServicesDoc {
  services: [Service],
  ...
}

input: ServicesDoc;

def replica_count(s) = try_int(s.replicas) ?? 0;

for s in input.services {
  let n = replica_count(s)
  order by n desc, s.name asc
  yield { s.name, s.team, replicas: n }
}
```

```sh
stury -f report.sq playground/files/services.yaml
```

---

## Next steps

- Already know `jq` or `SQL`? Read [Coming from jq and SQL](coming-from-jq-sql.md) for side-by-side translation tables.
- Read [Expressions, types, precedence, closures, modules, and embeds](expressions.md) for the full expression syntax.
- See [Queries, joins, grouping, and windows](queries-and-joins.md), [Patterns and universal search](patterns-and-search.md), [Parsing Expression Grammars (`~peg`)](peg.md), [Lossless updates and semantic facts](update-and-facts.md), and [Shapes and declarative validation](shapes-and-check.md).
