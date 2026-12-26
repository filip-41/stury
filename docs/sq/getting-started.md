# Getting Started with `sq`

This 5-minute tour introduces `sq` — `stury`'s default query, validation, and lossless update language — through runnable `stury` commands across JSON, YAML, TOML, XML, CSV, and NDJSON. All file examples use the sample files shipped in [playground/files/](../../playground/files/).

Because `sq` is the default language in `stury 0.6.0`, you can pass `sq` expressions directly without `--sq` (passing `--sq` explicitly is also accepted).

---

## 1. JSON: paths, defaults, and sequence auto-mapping

In `sq`, the current document is bound to `input`. Use `.field` to read members, `??` to coalesce `null` or missing (`absent`) values, and prefix function calls (`lower(trim(s))`) to transform values.

```sh
# Read a nested field with a fallback default
echo '{"user": {"name": "  Ada  ", "role": null}}' \
  | stury '{ name: lower(trim(input.user.name)), role: input.user.role ?? "member" }'
# {
#   "name": "ada",
#   "role": "member"
# }
```

Project an array into a lazy sequence with `[*]`. Passing a sequence to a single-value function maps element-wise automatically, while aggregates consume the sequence whole:

```sh
# Auto-map trim() and upper() over elements, then collect into an array
echo '{"tags": [" api ", " core", "web "]}' \
  | stury '[upper(trim(input.tags[*]))]'
# [
#   "API",
#   "CORE",
#   "WEB"
# ]

# Reduce a sequence with aggregates
echo '{"prices": [12, 25, 8, 15]}' \
  | stury '{ n: count(input.prices[*]), total: sum(input.prices[*]), avg: avg(input.prices[*]) }'
# {
#   "n": 4,
#   "total": 60,
#   "avg": 15
# }
```

---

## 2. YAML: `for` queries, ordering, and comments

[playground/files/services.yaml](../../playground/files/services.yaml) contains comments alongside service definitions. A `for` block filters, computes `let` bindings, sorts with `order by`, and streams outputs with `yield`:

```sh
stury -c '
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

Notice three details:

- `try_int(s.replicas)` converts `"4"` to `4` (returning `absent` on invalid text instead of raising an error), and `?? 0` provides a fallback.
- `.@comment_inline` reads YAML inline comments directly from the view without losing document provenance.
- Both `for` and `group` accept an optional header `where <cond>` immediately before `{` (e.g. `for s in input.services where s.team == "core" { ... }` or `group ... into rows where count(rows) > 1 { ... }`), while bare `where` clauses inside `{ ... }` stay available for filtering after `let` or `left_join`.

---

## 3. TOML: lossless edits, `doc update`, and declarative checks

[playground/files/server.toml](../../playground/files/server.toml) holds a `[server]` table with a comment, a port, and a native RFC 3339 timestamp:

```sh
# Validate rules declaratively with stury check --sq (check { ... } is optional under check --sq)
stury check --sq '
  assert on input.server.port: input.server.port > 0 and input.server.port < 65536 else "port out of range"
  warn on input.server.host: not ends_with(input.server.host, ".example") else "placeholder host"
' playground/files/server.toml

# Preview a lossless file edit (update { ... } is optional under edit --sq; comments stay byte-for-byte intact)
stury edit --sq --diff '
  set input.server.port = 9090
  insert tls = true after input.server.port
' playground/files/server.toml

# Or evaluate an in-memory expression-level update inside a query
stury 'input update { set input.port = 9090 }' playground/files/old.json
```

Use `-i` / `--in-place` on `stury edit --sq` to write the surgical edit back to disk atomically. Plain boolean checks (e.g. `stury check --sq 'input.server.port > 0' ...`) and shape-only checks (`shape ... input: ...;`) also work directly without wrapping in `check { ... }`.

---

## 4. XML: attributes and element text

Read XML attributes directly with `.&attr`, read element text with `text()`, and inspect values cleanly:

```sh
stury -c '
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

## 5. CSV: tabular `input` vs streaming `inputs`, grouping, windows (`over`), and joins

Tabular formats (CSV, TSV, Parquet, Arrow, and spreadsheets) bind `input` to the **whole array of row objects**, and also expose the row sequence as `inputs` for streaming relational queries. By contrast, per-record streaming formats (NDJSON, RFC 7464 JSON-seq, multi-doc YAML) evaluate `input` once per record and stream all records via `inputs` without requiring `-s`. CSV infers numeric and boolean columns automatically (pass `--all-strings` to keep everything as strings).

```sh
# Row filtering on CSV (input is the array of row objects)
stury -c 'for c in input where c.population >= 500000 { yield { c.city, c.population } }' \
  playground/files/cities.csv
# {"city":"Oslo","population":709000}
# {"city":"Stockholm","population":984000}

# Cross-row grouping over inputs, rendered as an aligned table (or --to markdown)
stury --to table '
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

# Analytical window ranking with over (...)
stury -c '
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

Join any file against a CSV lookup table with `--with` (`join`, `left_join`, `right_join`, `full_join`, `semi_join`, `anti_join`):

```sh
stury -c --with owners=playground/files/owners.csv '
  for s in input.services {
    left_join o in sources.owners on s.team == o.team
    yield { service: s.name, team: s.team, owner: o.owner ?? "unassigned" }
  }
' playground/files/services.yaml
```

---

## 6. NDJSON: streaming log analysis

[playground/files/access.ndjson](../../playground/files/access.ndjson) is line-delimited JSON. Per-record queries stream line by line with bounded memory, and `inputs` aggregates across the whole stream:

```sh
# Parse URLs and classify IP addresses per record
stury -c '
  let u = parse_url(input.url);
  { path: u.path, ms: input.ms, ip_class: ip_class(input.ip) }
' playground/files/access.ndjson
# {"path":"/cart","ms":120,"ip_class":"private"}
# {"path":"/home","ms":80,"ip_class":"global"}
# {"path":"/cart","ms":340,"ip_class":"private"}

# Compute p95 latency per path across the whole stream
stury -c '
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

For anything longer than a one-liner, save your program in a `.sq` file (passing a `.sq` file to `-f` selects `sq` automatically, and `import "helpers.sq" as h` / `import "std/net" as net` organize reusable libraries):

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

- Already know `jq` or `SQL`? Read [Coming from jq & SQL](coming-from-jq-sql.md) for a side-by-side translation table.
- Dive into the language semantics and operator precedence in [Expressions, Types, Closures, Modules & Embeds](expressions.md).
- Explore [Queries, Joins, Grouping & Windows](queries-and-joins.md), [Patterns and Universal Search](patterns-and-search.md), [Parsing Expression Grammars (`~peg`)](peg.md), [Lossless Updates & Semantic Facts](update-and-facts.md), and [Shapes & Declarative Checks](shapes-and-check.md).
