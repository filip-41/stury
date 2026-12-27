# Structural shapes and declarative validation (`shape` and `check`)

`sq` lets you declare lightweight structural types (`shape`) and multi-rule validation blocks (`check { ... }`) that report every failure with its document path, source line/column, and severity. Findings work with all CLI CI reporters (`--report json|sarif|github|gitlab|junit`) and library callers.

## Type expressions

| Syntax | Meaning |
| --- | --- |
| `bool`, `int`, `float`, `number`, `string`, `bytes`, `date`, `time`, `datetime` | Scalar types |
| `any`, `seq` | Dynamic value / sequence parameter |
| `[T]` | List of `T` |
| `{T}` | String-keyed map with values of type `T` |
| `{ a: int, b?: string }` / `{ a: int, ... }` | Inline closed or open (`...`) object type |
| `T?` | Nullable `T` (`T` or `null`) |
| `A \| B` | Union type |
| `ShapeName` / `alias.ShapeName` | Reference to a named `shape` (local or imported) |

## Structural `shape` declarations

Define reusable object contracts with `shape`. Shapes are closed by default (extra keys are flagged, and typos in field names get `did_you_mean` suggestions at compile time). Append `...` to allow extra keys:

```sq
shape Endpoint {
  host: string,
  port: int,
  tls?: bool,
}

shape Config {
  service: string,
  endpoints: [Endpoint],
  ...
}

input: Config
```

A program that only declares `shape` definitions and `input:` validates the document against that shape automatically in check mode (`stury check --sq`).

## Declarative `check { ... }` blocks

`check { ... }` evaluates every `assert` and `warn` rule against `input` and reports all findings together instead of stopping at the first error:

```sq
shape Deploy {
  name: string,
  replicas: int,
  env: string,
  ports: [int],
}

input: Deploy

check {
  assert input.replicas >= 1 else "replicas must be at least 1"
  assert input.env in ["dev", "staging", "prod"] else f"unknown env: {input.env}"
  warn input.replicas >= 2 else "single replica provides no failover"

  for p in input.ports {
    assert on p: (p >= 1 and p <= 65535) else f"port {p} out of range"
  }
}
```

### Statements inside `check`

- `let pat[: Type] = expr`: Local helper bindings.
- `where cond`: Skips the remaining rules in the current scope when false.
- `assert [on view:] cond [else message]`: Emits an error when `cond` is false. Optional `on view:` pins the reported line, column, and path to a specific node.
- `warn [on view:] cond [else message]`: Emits a warning when `cond` is false.
- `for pat in source [where cond] { ... }`: Runs rules over each element while keeping per-element paths and locations.

Under `stury check --sq`, bare `assert`/`warn`/`for` statements or a plain boolean expression wrap automatically into `check { ... }`.
