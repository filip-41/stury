# Getting Started with `sq`

This 5-minute tour introduces `sq` through runnable `stury --sq` commands across JSON, YAML, TOML, XML, CSV, and NDJSON. All file examples use the sample files shipped in [docs/demo/files/](../demo/files/).

---

## 1. JSON: paths, defaults, and pipes

In `sq`, the current document is bound to `input`. Use `.field` to read members, `??` to coalesce `null` or missing (`absent`) values, and `|` to pass values left-to-right into functions or postfix steps.

```sh
# Read a nested field with a fallback default
echo '{"user": {"name": "  Ada  ", "role": null}}' \
  | stury --sq '{ name: input.user.name | trim() | lower(), role: input.user.role ?? "member" }'
# {
#   "name": "ada",
#   "role": "member"
# }
```

Project an array into a lazy sequence with `[*]`, and pipe a sequence into either a single-value function (which maps element-wise) or an aggregate function (which reduces the sequence):

```sh
# Auto-map trim() and upper() over elements, then collect into an array
echo '{"tags": [" api ", " core", "web "]}' \
  | stury --sq '[input.tags[*] | trim() | upper()]'
# [
#   "API",
#   "CORE",
#   "WEB"
# ]

# Reduce a sequence with aggregates
echo '{"prices": [12, 25, 8, 15]}' \
  | stury --sq '{ n: input.prices[*] | count(), total: input.prices[*] | sum(), avg: input.prices[*] | avg() }'
# {
#   "n": 4,
#   "total": 60,
#   "avg": 15
# }
```

---

## 2. YAML: `for` queries, ordering, and comments

`docs/demo/files/services.yaml` contains comments alongside service definitions. A `for` block filters, computes `let` bindings, sorts with `order by`, and streams outputs with `yield`:

```sh
stury --sq -c '
  for s in input.services {
    let r = try_int(s.replicas) ?? 0
    where r >= 2
    order by r desc, s.name asc
    yield { s.name, s.team, replicas: r, note: first(s.name.@comment_inline) ?? null }
  }
' docs/demo/files/services.yaml
# {"name":"worker","team":"data","replicas":4,"note":null}
# {"name":"api","team":"core","replicas":3,"note":null}
# {"name":"web","team":"core","replicas":2,"note":"behind the CDN"}
```

Notice three details:
- `try_int(s.replicas)` converts `"4"` to `4` (returning `absent` on invalid text instead of raising an error), and `?? 0` provides a fallback.
- `.@comment_inline` reads the YAML inline comment directly from the view without losing document provenance.
- Both `for` and `group` also accept an optional header `where <cond>` immediately before `{` (e.g. `for s in input.services where s.team == "core" { ... }` or `group ... into rows where count(rows) > 1 { ... }`), while bare `where` clauses inside `{ ... }` stay available for filtering after `let` or `left_join`.

---

## 3. TOML: lossless edits and declarative checks

`docs/demo/files/server.toml` holds a `[server]` table with a comment, a port, and a native RFC 3339 timestamp:

```sh
# Query fields and format the native datetime
stury --sq '{ host: input.server.host, port: input.server.port, day: date_trunc(input.server.started, "day") }' \
  docs/demo/files/server.toml

# Validate rules declaratively with stury check --sq (check { ... } is optional under check --sq)
stury check --sq '
  assert on input.server.port: input.server.port > 0 and input.server.port < 65536 else "port out of range"
  warn on input.server.host: not ends_with(input.server.host, ".example") else "placeholder host"
' docs/demo/files/server.toml

# Preview a lossless edit (update { ... } is optional under edit --sq; comments stay byte-for-byte intact)
stury edit --sq --diff '
  set input.server.port = 9090
  insert tls = true after input.server.port
' docs/demo/files/server.toml
```

Use `-i` / `--in-place` on `stury edit --sq` to write the surgical edit back to disk atomically. Plain boolean checks (e.g. `stury check --sq 'input.server.port > 0' ...`) and shape-only checks (`shape ... input: ...;`) also work directly without wrapping in `check { ... }`.

---

## 4. XML: attributes and element text

Read XML attributes directly with `.&attr`, read element text with `text()`, and destructure records with `match` or `let`:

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
' docs/demo/files/order.xml
# {"order_id":"42","sku":"A1","qty":3,"valid_qty":true}
# {"order_id":"42","sku":"B2","qty":0,"valid_qty":false}
```

---

## 5. CSV: framed rows vs slurped grouping and joins

CSV, TSV, and NDJSON are **framed** formats: by default, `sq` evaluates once per record with `input` bound to the current row. Pass `-s` / `--slurp` to bind all records as the lazy sequence `inputs` for cross-row grouping, sorting, or aggregation. Remember `--infer` when you want numeric CSV cells typed as numbers rather than strings.

```sh
# Per-record filtering on CSV (top-level absent emits nothing)
stury --infer --sq -c 'if input.population >= 500000 then { input.city, input.population }' \
  docs/demo/files/cities.csv
# {"city":"Oslo","population":709000}
# {"city":"Stockholm","population":984000}

# Cross-row grouping with -s + inputs, rendered as a Markdown table
stury -s --infer --sq --to markdown '
  group c in inputs by country = c.country into rows {
    order by sum(rows[*].population) desc
    yield {
      country,
      cities: count(rows),
      total_pop: sum(rows[*].population),
      largest: max(rows[*].population),
    }
  }
' docs/demo/files/cities.csv
```

You can also join any file against a CSV lookup table with `--with`:

```sh
stury --sq -c --with owners=docs/demo/files/owners.csv '
  for s in input.services {
    left_join o in sources.owners on s.team == o.team
    yield { service: s.name, team: s.team, owner: o.owner ?? "unassigned" }
  }
' docs/demo/files/services.yaml
```

---

## 6. NDJSON: streaming log analysis

`docs/demo/files/access.ndjson` is line-delimited JSON. Per-record queries stream line by line with bounded memory; `-s` collects across the log stream:

```sh
# Parse URLs and classify IP addresses per record
stury --sq -c '
  let u = parse_url(input.url);
  { path: u.path, ms: input.ms, ip_class: ip_class(input.ip) }
' docs/demo/files/access.ndjson
# {"path":"/cart","ms":120,"ip_class":"private"}
# {"path":"/home","ms":80,"ip_class":"global"}
# {"path":"/cart","ms":340,"ip_class":"private"}

# Compute p95 latency per path across the whole stream
stury -s --sq -c '
  group r in inputs by path = parse_url(r.url).path into rows {
    order by path
    yield {
      path,
      requests: count(rows),
      avg_ms: avg(rows[*].ms) | round(1),
      p95_ms: percentile(rows[*].ms, 0.95),
    }
  }
' docs/demo/files/access.ndjson
```

---

## 7. Saving programs in `.sq` files

For anything longer than a one-liner, save your program in a `.sq` file. Passing a `.sq` file to `-f` automatically selects `--sq`:

```sq
# report.sq
shape Service {
  name: string,
  team: string,
  replicas: any,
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
stury -f report.sq docs/demo/files/services.yaml
```

---

## Next steps

- Already know `jq` or `SQL`? Read [Coming from jq & SQL](coming-from-jq-sql.md) for a side-by-side translation table.
- Dive into the language semantics in [Expressions, Values, and Pipes](expressions-and-pipes.md).
- Explore [Queries, Grouping, and Joins](queries-and-joins.md), [Patterns and Universal Search](patterns-and-search.md), [Lossless Updates and Metadata Facts](update-and-facts.md), and [Shapes and Declarative Checks](shapes-and-check.md).
