# JSON Schema Conformance

stury vendors the official [JSON-Schema-Test-Suite](https://github.com/json-schema-org/JSON-Schema-Test-Suite)
(commit `245a45abc90190c0bff04d97e6d2b541b4bb9f12`, MIT license) at
`src/lib/schema/schema/test/conformance/JSON-Schema-Test-Suite/` and runs it in
[src/lib/schema/schema/test/conformance_test.odin](../src/lib/schema/schema/test/conformance_test.odin) as part of
`make test`, `make gate`, and CI (`make check` is the fast compile/check edit loop).

Every compiled schema is verified across all three validation entry points on every test instance:

1. **Streaming verdict** (`json.check` without a sink, no intermediate DOM)
2. **Streaming all-errors** (`json.check` with a `check.Sink`)
3. **Built-document check** (`schema.check_document`)

Remote `$ref` fixtures (`http://localhost:1234/...`) are served directly from the vendored `remotes/` directory via
`schema.Ref_Loader`. Format test suites (`optional/format/*.json`) run with `format_assert = true`.

## Pass Matrix by Draft

Measured on the current tree with:

```sh
STURY_SCHEMA_MATRIX=1 make test-one P=lib/schema/schema T=json_schema_test_suite_conformance
```

| Draft | Required Groups (Compiled) | Required Cases (Pass) | Optional Cases (Pass / Excluded) | Format Cases (Pass) | Wrong |
| :--- | ---: | ---: | ---: | ---: | ---: |
| `draft2020-12` | 385 / 385 | 1,300 / 1,300 (100%) | 150 / 164 (14 excluded) | 910 / 910 (100%) | 0 |
| `draft2019-09` | 374 / 374 | 1,259 / 1,259 (100%) | 146 / 160 (14 excluded) | 910 / 910 (100%) | 0 |
| `draft7` | 259 / 259 | 927 / 927 (100%) | 116 / 120 (4 excluded) | 830 / 830 (100%) | 0 |
| `draft6` | 234 / 234 | 839 / 839 (100%) | 108 / 108 (0 excluded) | 417 / 417 (100%) | 0 |
| `draft4` | 161 / 161 | 616 / 616 (100%) | 102 / 102 (0 excluded) | 294 / 294 (100%) | 0 |
| **Total** | **1,413 / 1,413** | **4,941 / 4,941 (100%)** | **622 / 654 (32 excluded)** | **3,361 / 3,361 (100%)** | **0** |

## Known Exclusions (32 Optional Cases)

All required and format-assertion tests run. The 32 excluded cases are in two optional files:

- `optional/content.json` (`draft7`: 4 cases; `draft2019-09` / `draft2020-12`: annotation-only per spec):
  `contentEncoding`, `contentMediaType`, and `contentSchema` are treated as annotations rather than validation
  assertions.
- `optional/dependencies-compatibility.json` (`draft2019-09`: 14 cases; `draft2020-12`: 14 cases): legacy Draft-07
  `dependencies` compatibility mode inside Draft 2019-09 and Draft 2020-12 schemas (Draft 4, 6, and 7 `dependencies`
  pass in their own required suites).
