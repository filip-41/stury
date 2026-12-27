# Schemas: validation, inference, breaking changes, and codegen

`stury` validates files against JSON Schema, W3C XSD 1.0, XML DTD, or SQL `CREATE TABLE` DDL. Beyond validation, it infers starting schemas from sample data, checks schema pull requests for breaking changes with verified counterexamples, generates database migration plans, and emits Rust, TypeScript, Python, SQL, or JSON Schema definitions.

Here is a quick check of [`playground/files/users.ndjson`](../../playground/files/users.ndjson) against [`playground/files/user.schema.json`](../../playground/files/user.schema.json):

```sh
stury check --schema playground/files/user.schema.json playground/files/users.ndjson
```

```text
playground/files/users.ndjson:2: /name: [minLength] minLength
playground/files/users.ndjson:2: /age: [minimum] minimum
playground/files/users.ndjson:3: /age: [type] type
playground/files/users.ndjson:3: <root>: [required] required
```

Pass `--format json` (or `--to json`) for structured error output, or `--report sarif|github|gitlab|junit` for CI integration.

## Validating documents across schema dialects

`stury check --schema` detects the schema dialect automatically from its file extension and contents:

| Schema dialect | Extensions / flags | Notes |
| --- | --- | --- |
| JSON Schema | `.json`, `.schema`, `--schema-draft` | Supports Draft-04, Draft-06, Draft-07, Draft 2019-09, and Draft 2020-12 |
| W3C XSD 1.0 | `.xsd` | Validates XML elements, attributes, types, and content models |
| XML DTD | `.dtd`, `--dtd` | External `.dtd` files or inline `<!DOCTYPE [...]>` subsets |
| SQL DDL | `.sql`, `.ddl` | Validates `CREATE TABLE` columns, `NOT NULL`, types, and `CHECK` constraints |

### JSON Schema across formats

A JSON Schema is not limited to `.json` files. `stury` validates YAML, TOML, JSONC, JSON5, NDJSON, CSV, TSV, Parquet, Arrow, and spreadsheets against the same schema without a separate conversion step:

```sh
# Validate YAML against JSON Schema
stury check --schema playground/files/project/schemas/deploy.schema.json \
  playground/files/deploy.yaml

# Validate TOML or CSV against your own (or inferred) JSON Schemas
stury check --schema server.schema.json playground/files/server.toml
stury check --schema city.schema.json playground/files/cities.csv
```

Two flags tune JSON Schema behavior when needed:

- `--schema-draft 4|6|7|2019-09|2020-12` overrides the dialect when a schema omits `$schema` (default: `2020-12`).
- `--format-assert` and `--no-format` turn JSON Schema `format` checks (such as `"format": "email"` or `"format": "date-time"`) on or off. Draft 2019-09 and Draft 2020-12 treat `format` as an annotation by default, so pass `--format-assert` if you want invalid emails or dates to fail validation:

```sh
# Passes by default in Draft 2020-12 (format is annotation-only)
stury check --schema email.schema.json bad_email.json

# Fails with exit 1 when format assertions are enabled
stury check --schema email.schema.json --format-assert bad_email.json
# bad_email.json: /email: [format] format
```

### W3C XSD 1.0

Validate XML files directly against an `.xsd` schema. On [`playground/files/order.xml`](../../playground/files/order.xml), the second `<item>` holds `"zero"` where [`playground/files/order.xsd`](../../playground/files/order.xsd) requires `xs:integer`:

```sh
stury check --schema playground/files/order.xsd playground/files/order.xml
```

```text
playground/files/order.xml: /order/item: [xsd-numeric] invalid numeric
```

### XML DTD

Validate against an external `.dtd` file by passing it to `--schema`, or validate an XML file's own internal `<!DOCTYPE [...]>` subset with `--dtd`:

```sh
# External DTD
stury check --schema note.dtd note.xml

# Internal <!DOCTYPE [...]> subset inside the XML file itself
stury check --dtd note_with_doctype.xml
```

```text
note_with_doctype.xml: /note: [xsd-content-model] unexpected element
```

### SQL `CREATE TABLE` DDL

If your contract lives in a SQL schema file like [`playground/files/users.sql`](../../playground/files/users.sql):

```sql
CREATE TABLE users (
  name TEXT NOT NULL,
  age INTEGER CHECK (age >= 0)
);
```

You can validate NDJSON, JSON, CSV, or Parquet records directly against it:

```sh
stury check --schema playground/files/users.sql playground/files/users.ndjson
```

```text
playground/files/users.ndjson:2: /age: [minimum] minimum
playground/files/users.ndjson:3: /age: [type] type
playground/files/users.ndjson:3: <root>: [required] required
```

## Local `$ref` and `xs:include` resolution

On the CLI, `stury` resolves local file references (`$ref` in JSON Schema, `xs:include` and `xs:import` in XSD) relative to the schema file's directory by default (`--allow-files`).

- File resolution is jailed to the schema's directory: `..` traversal, absolute paths, and symlinks pointing outside that directory are refused, and total resolved bytes are bounded by `min(--max-memory, 16 MiB)`.
- `stury` never makes network requests for `http://` or `https://` schema URIs.
- Pass `--no-file-refs` when you want strict self-contained mode that refuses external local files:

```sh
stury check --schema main.schema.json --no-file-refs payload.json
# stury: main.schema.json: unresolved schema reference `stury-fs://local/root/defs.schema.json`
```

## Inferring a starting schema from sample data

When you inherit undocumented data files, `stury schema infer` inspects JSON, NDJSON, YAML, TOML, CSV, TSV, Parquet, Arrow, or spreadsheet samples and emits a Draft 2020-12 JSON Schema (default) or SQL `CREATE TABLE` DDL.

Infer a JSON Schema from [`playground/files/cities.csv`](../../playground/files/cities.csv):

```sh
stury schema infer playground/files/cities.csv
```

```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "maxProperties": 3,
  "minProperties": 3,
  "properties": {
    "city": {
      "maxLength": 9,
      "minLength": 4,
      "type": "string"
    },
    "country": {
      "maxLength": 2,
      "minLength": 2,
      "type": "string"
    },
    "population": {
      "maximum": 984000,
      "minimum": 286000,
      "type": "integer"
    }
  },
  "required": [
    "city",
    "country",
    "population"
  ],
  "type": "object"
}
```

When sample rows contain mixed types (as in `playground/files/users.ndjson`, where `age` is an integer on lines 1 and 2 and a string on line 3), inference emits an `anyOf` union and drops `name` from `required` because line 3 omits it.

To infer SQL DDL instead, pass `--dialect sql-ddl` and `--table NAME` (or `--name TypeName`, which converts to snake_case when `--table` is omitted):

```sh
stury schema infer playground/files/cities.csv --dialect sql-ddl --table cities
```

```sql
CREATE TABLE cities (
  city VARCHAR(9) NOT NULL CHECK (LENGTH(city) >= 4),
  country VARCHAR(2) NOT NULL CHECK (LENGTH(country) >= 2),
  population BIGINT NOT NULL CHECK (population >= 286000) CHECK (population <= 984000)
);
```

Useful inference flags:

- `--two-pass`: buffers the input samples (bounded by `--max-memory`), validates every sample against the inferred schema, and widens any failing constraint until all observed inputs pass.
- `--dialect json-schema|sql-ddl`: choose JSON Schema (default) or SQL DDL output.
- `--table NAME` / `--name NAME`: set the SQL table name or root type name.
- `-o FILE` (or `--out FILE`): write the schema directly to a file atomically.

## Catching breaking schema changes before merge

`stury schema impact <OLD> <NEW>` compares two schemas statically and checks whether changes break compatibility. If a change is breaking, `stury` produces a concrete counterexample witness: a value that is valid under one schema and rejected by the other.

### Compatibility modes (`--mode`)

- `backward` *(default)*: can code using the **new** schema still read data produced under the **old** schema? Every document accepted by `OLD` must be accepted by `NEW`.
- `forward`: can older consumers still using the **old** schema read data produced under the **new** schema? Every document accepted by `NEW` must be accepted by `OLD`.
- `full`: both backward and forward compatible at the same time.

Compare [`playground/files/v1.schema.json`](../../playground/files/v1.schema.json) (`minimum: 0`) against [`playground/files/v2.schema.json`](../../playground/files/v2.schema.json) (`minimum: 1`):

```sh
stury schema impact playground/files/v1.schema.json playground/files/v2.schema.json
```

```text
mode: backward
verdict: breaking
  [breaking] /properties/id (constraint_tightened): property `id` (constraint_tightened) breaks Backward compatibility (rule `minimum`; witness: 0)
```

`stury` proves the break with `witness: 0`: an older record with `{"id": 0}` was valid in `v1` and fails `minimum` in `v2`.

Pass `--format json` for CI scripts:

```sh
stury schema impact playground/files/v1.schema.json playground/files/v2.schema.json --format json
```

```json
{"mode":"backward","verdict":"breaking","findings":[{"pointer":"/properties/id","change_kind":"constraint_tightened","classification":"breaking","summary":"property `id` (constraint_tightened) breaks Backward compatibility (rule `minimum`; witness: 0)","witness":"0","violated_rule":"minimum","failing_path":""}],"requires_data_scan":true}
```

Checking the same pair in `--mode forward` succeeds because any record with `id >= 1` is also `>= 0`:

```sh
stury schema impact playground/files/v1.schema.json playground/files/v2.schema.json --mode forward
```

```text
mode: forward
verdict: compatible
  [compatible] /properties/id (constraint_tightened): property `id` (constraint_tightened) is Forward-compatible
```

Exit codes make `schema impact` easy to gate in CI:

- Exit `0`: `compatible`.
- Exit `1`: `breaking` or `review_required`.

## Generating migration plans

`stury schema migrate <OLD> <NEW> --table NAME` turns a schema diff into a concrete SQL rollout plan.

When a change is backward-compatible and does not rewrite existing rows (for example, adding a nullable column to a SQL table, adding an optional property to a closed JSON Schema with `"additionalProperties": false`, or dropping `NOT NULL`), `stury` emits direct online-safe DDL:

```sh
stury schema migrate v1.sql v2_add_bio.sql --table users
```

```sql
-- Safe online DDL
ALTER TABLE "users" ADD COLUMN "bio" TEXT;
```

When a change is breaking or requires a table rewrite (tightening a constraint, adding a required column without a default, dropping a column, or changing a column type), `stury` generates a 3-phase expand-backfill-contract plan so readers and writers can roll forward without downtime.

Here is the plan for `v1.schema.json` to `v2.schema.json`:

```sh
stury schema migrate playground/files/v1.schema.json playground/files/v2.schema.json --table items
```

```sql
-- Phase 1: Expand: add nullable shadow columns/constraints
ALTER TABLE "items" ADD COLUMN "id__v2" JSONB;

-- Phase 2: Backfill & Tier 2 Data Scan: migrate and verify rows
-- Dual-write & backfill "items"."id" -> "id__v2"; verify with Tier 2

-- Phase 3: Contract: validate constraints and swap/drop columns
ALTER TABLE "items" DROP COLUMN "id"; ALTER TABLE "items" RENAME COLUMN "id__v2" TO "id";
```

And here is a mixed table change that adds a required `email` column, drops `age`, and changes `id` from integer to string:

```sql
-- Phase 1: Expand: add nullable shadow columns/constraints
ALTER TABLE "users" ADD COLUMN "email" TEXT; -- nullable during expand
-- Phase 1: stop writing "users"."age" in producers
ALTER TABLE "users" ADD COLUMN "id__v2" TEXT;

-- Phase 2: Backfill & Tier 2 Data Scan: migrate and verify rows
-- Backfill "users"."email" and verify with Tier 2 schema validator
-- Phase 2: confirm no active readers depend on "users"."age"
-- Dual-write & backfill "users"."id" -> "id__v2"; verify with Tier 2

-- Phase 3: Contract: validate constraints and swap/drop columns
ALTER TABLE "users" ALTER COLUMN "email" SET NOT NULL;
ALTER TABLE "users" DROP COLUMN "age";
ALTER TABLE "users" DROP COLUMN "id"; ALTER TABLE "users" RENAME COLUMN "id__v2" TO "id";
```

Notice that adding a typed property to an *open* JSON Schema (one without `"additionalProperties": false`) also produces a 3-phase plan instead of safe online DDL, because existing documents might already contain that key with a conflicting type.

Pass `--format json` to inspect `safe_ddl`, `phases[]`, and `requires_data_scan` programmatically, or `-o migration.sql` to save the plan to disk.

## Generating typed code

`stury schema codegen <SCHEMA> --target TARGET` generates typed definitions from JSON Schema, SQL DDL, or XSD schemas. Supported targets are `rust` (`rs`), `ts` (`typescript`), `python` (`py`), `sql` (`sql-ddl`, `ddl`), and `json-schema`.

### Rust (`--target rust`, `--serde` / `--no-serde`)

By default, Rust output derives `Debug, Clone, PartialEq` (`--no-serde`). Add `--serde` to include `Serialize, Deserialize` and `skip_serializing_if` annotations on optional fields:

```sh
stury schema codegen playground/files/user.schema.json --target rust --name User --serde
```

```rust
extern crate alloc;
use alloc::string::String;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct User {
  #[serde(default, skip_serializing_if = "Option::is_none")]
  pub age: Option<i64>,
  pub name: String,
}
```

### TypeScript (`--target ts`)

```sh
stury schema codegen playground/files/user.schema.json --target ts --name User
```

```ts
export interface User {
  age?: number;
  name: string;
}
```

### Python (`--target python`, `--python-style dataclass|typeddict`)

Python codegen defaults to `@dataclass` and also supports `TypedDict` via `--python-style typeddict`:

```sh
stury schema codegen playground/files/user.schema.json --target python --name User
```

```python
from __future__ import annotations
from dataclasses import dataclass
from typing import Any, Literal, Union


@dataclass
class User:
  name: str
  age: int | None = None
```

```sh
stury schema codegen playground/files/user.schema.json \
  --target python --name User --python-style typeddict
```

```python
from __future__ import annotations
from typing import Any, Literal, TypedDict, Union


class _UserRequired(TypedDict):
  name: str


class User(_UserRequired, total=False):
  age: int
```

### SQL DDL and JSON Schema cross-generation

You can also convert between schema dialects. Generate SQL `CREATE TABLE` DDL from a JSON Schema:

```sh
stury schema codegen playground/files/user.schema.json --target sql --table users
```

```sql
CREATE TABLE users (
  age BIGINT CHECK (age >= 0),
  name TEXT NOT NULL CHECK (LENGTH(name) >= 2)
);
```

Or generate a Draft 2020-12 JSON Schema from an existing SQL DDL file:

```sh
stury schema codegen playground/files/users.sql --target json-schema
```

```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "additionalProperties": false,
  "properties": {
    "age": {
      "maximum": 2147483647,
      "minimum": 0,
      "type": [
        "integer",
        "null"
      ]
    },
    "name": {
      "type": "string"
    }
  },
  "required": [
    "name"
  ],
  "type": "object"
}
```

Use `-o FILE` (or `--out FILE`) with any target to write generated definitions straight to disk.

## See also

- [Validating configs and enforcing rules in CI](ci-and-validation.md)
- [Schema conformance details](../schema-conformance.md)
- [Structural shapes and `check` blocks in `sq`](../sq/shapes-and-check.md)
- [CLI reference](../cli.md)
