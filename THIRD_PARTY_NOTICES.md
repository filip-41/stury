# Third-Party Notices

`stury` is licensed under the [MIT License](LICENSE). This file records all direct and transitive Rust crate dependencies (generated from `cargo metadata --format-version 1 --all-features`), third-party test fixtures, and published format/algorithm attributions.

---

## Rust Crate Dependencies

### Direct Dependencies (`Cargo.toml`)

| Crate | Version | License | Feature Scope | Repository |
| --- | --- | --- | --- | --- |
| `base64` | `0.23.1` | `MIT OR Apache-2.0` | `query-core` | https://github.com/marshallpierce/rust-base64 |
| `lexopt` | `0.3.2` | `MIT` | `cli` | https://github.com/blyxxyz/lexopt |
| `libm` | `0.2.16` | `MIT` | `__sketches`, `fmt-sheet` | https://github.com/rust-lang/compiler-builtins |
| `memchr` | `2.8.4` | `Unlicense OR MIT` | unconditional | https://github.com/BurntSushi/memchr |
| `miniz_oxide` | `0.9.1` | `MIT OR Zlib OR Apache-2.0` | `io-gzip` | https://github.com/Frommi/miniz_oxide/tree/master/miniz_oxide |
| `regex-automata` | `0.4.19` | `MIT OR Apache-2.0` | `__regex` | https://github.com/rust-lang/regex |
| `ruzstd` | `0.9.1` | `MIT` | `io-zstd` | https://github.com/KillingSpark/zstd-rs |
| `serde` | `1.0.230` | `MIT OR Apache-2.0` | `serde` (opt-in only) | https://github.com/serde-rs/serde |
| `zlib-rs` | `0.6.10` | `Zlib` | `io-gzip` (non-Wasm) | https://github.com/trifectatechfoundation/zlib-rs |
| `zstd` | `0.14.6` | `BSD-3-Clause` | `io-zstd-c` (non-Wasm) | https://github.com/gyscos/zstd-rs |

### Transitive Dependencies (`Cargo.lock`)

| Crate | Version | License | Pulled In By | Repository |
| --- | --- | --- | --- | --- |
| `adler2` | `2.0.1` | `0BSD OR MIT OR Apache-2.0` | `miniz_oxide` | https://github.com/oyvindln/adler2 |
| `aho-corasick` | `1.1.5` | `Unlicense OR MIT` | `regex-automata` | https://github.com/BurntSushi/aho-corasick |
| `cc` | `1.15.0` | `MIT OR Apache-2.0` | `zstd-sys` (build) | https://github.com/rust-lang/cc-rs |
| `cfg-if` | `1.0.5` | `MIT OR Apache-2.0` | `getrandom` | https://github.com/rust-lang/cfg-if |
| `find-msvc-tools` | `0.1.18` | `MIT OR Apache-2.0` | `cc` (build) | https://github.com/rust-lang/cc-rs |
| `getrandom` | `0.4.4` | `MIT OR Apache-2.0` | `jobserver` | https://github.com/rust-random/getrandom |
| `jobserver` | `0.1.36` | `MIT OR Apache-2.0` | `cc` (build) | https://github.com/rust-lang/jobserver-rs |
| `libc` | `0.2.192` | `MIT OR Apache-2.0` | `cc`, `getrandom`, `jobserver` | https://github.com/rust-lang/libc |
| `pkg-config` | `0.3.34` | `MIT OR Apache-2.0` | `zstd-sys` (build) | https://github.com/rust-lang/pkg-config-rs |
| `proc-macro2` | `1.0.109` | `MIT OR Apache-2.0` | `serde_derive` (opt-in `serde`) | https://github.com/dtolnay/proc-macro2 |
| `quote` | `1.0.47` | `MIT OR Apache-2.0` | `serde_derive` (opt-in `serde`) | https://github.com/dtolnay/quote |
| `r-efi` | `7.2.0` | `MIT OR Apache-2.0 OR LGPL-2.1-or-later` | `getrandom` (UEFI target) | https://github.com/r-efi/r-efi |
| `regex-syntax` | `0.8.12` | `MIT OR Apache-2.0` | `regex-automata` | https://github.com/rust-lang/regex |
| `serde_core` | `1.0.230` | `MIT OR Apache-2.0` | `serde` (opt-in) | https://github.com/serde-rs/serde |
| `serde_derive` | `1.0.230` | `MIT OR Apache-2.0` | `serde` (opt-in) | https://github.com/serde-rs/serde |
| `shlex` | `2.0.1` | `MIT OR Apache-2.0` | `cc` (build) | https://github.com/comex/rust-shlex |
| `syn` | `3.0.10` | `MIT OR Apache-2.0` | `serde_derive` (opt-in `serde`) | https://github.com/dtolnay/syn |
| `unicode-ident` | `1.0.27` | `(MIT OR Apache-2.0) AND Unicode-3.0` | `proc-macro2` (opt-in `serde`) | https://github.com/dtolnay/unicode-ident |
| `zstd-safe` | `8.5.0` | `BSD-3-Clause` | `zstd` (`io-zstd-c`) | https://github.com/gyscos/zstd-rs |
| `zstd-sys` | `2.2.1+zstd.1.6.0` | `BSD-3-Clause AND BSD-2-Clause` | `zstd` (`io-zstd-c`, bundles Meta Zstandard 1.6.0) | https://github.com/gyscos/zstd-rs |

*(Workspace crates `stury`, `stury-derive`, and `stury-c` are authored in this repository under the MIT License. `stury-derive` has zero external dependencies.)*

### License Summary

All external crates are redistributed under permissive open-source licenses compatible with `stury`'s MIT License:

- **MIT / Apache-2.0 / Unlicense / 0BSD / Zlib / Unicode-3.0:** Permissive licenses requiring preservation of copyright and permission notices in source or binary distributions.
- **BSD-2-Clause & BSD-3-Clause (`zstd`, `zstd-safe`, `zstd-sys` / Zstandard):** Requires preserving copyright notices, list of conditions, and disclaimer, and prohibits unauthorized endorsement using contributor names.
- **`r-efi`:** Used exclusively under the `MIT` or `Apache-2.0` option of its triple license (`MIT OR Apache-2.0 OR LGPL-2.1-or-later`).

---

## Published Specifications & Algorithm Attributions

`stury` contains clean-room Rust implementations informed by the following open specifications and peer-reviewed algorithms:

- **Apache Arrow C Data & C Stream Interface / IPC Format** — Apache Software Foundation (Apache-2.0 specification).
- **Apache Parquet Format, Page Index, Split Block Bloom Filter (`Sbbf256`), and VARIANT v1 Specification** — Apache Software Foundation (Apache-2.0 specification).
- **Vortex Encoding Cascades & ALP / ALP-RD** — Inspired by SpiralDB Vortex columnar encoding architecture and Afroozeh et al., *"ALP: Adaptive Lossless floating-Point Compression"* (SIGMOD 2024).
- **UltraLogLog** — Otmar Ertl, *"UltraLogLog: A Practical and More Space-Efficient Alternative to HyperLogLog for Approximate Distinct Counting"* (VLDB 2024).
- **KLL Quantile Sketch** — Karnin, Lang, Liberty, *"Optimal Quantile Approximation in Streams"* (FOCS 2016).
- **DDSketch** — Masson, Rim, Lee, *"DDSketch: A Fast and Fully-Mergeable Quantile Sketch with Relative-Error Guarantees"* (VLDB 2019).
- **Trigram Regular Expression Indexing** — Russ Cox, *"Regular Expression Matching with a Trigram Index"* (2012).
- **W3C XSD 1.0 Counting Glushkov Automata & UPA** — Kilpeläinen & Tuhkanen / W3C XML Schema 1.0 specification.

---

## Derived Data Tables & Upstream Notices

### WHATWG HTML Living Standard & Encoding Standard

- **Sources:** https://html.spec.whatwg.org/ and https://encoding.spec.whatwg.org/
- **Locations:** `tools/generators/data/entities.json`, `src/formats/html/entities/*.bin` (generated by `tools/generators/html_entities.py`), and HTML encoding label tables in `src/formats/html/`
- **License:** Creative Commons Attribution 4.0 International License (CC-BY 4.0) — https://creativecommons.org/licenses/by/4.0/

`tools/generators/data/entities.json` is the WHATWG HTML Living Standard's table of named character references (`https://html.spec.whatwg.org/entities.json`), and `src/formats/html/entities/*.bin` is the trie generated from it by `tools/generators/html_entities.py`. The HTML encoding label tables derive from the WHATWG Encoding Standard (`https://encoding.spec.whatwg.org/encodings.json`). The standards are © WHATWG (Apple, Google, Mozilla, Microsoft), licensed under the Creative Commons Attribution 4.0 International License. `stury` changed the tables' form, not their entries.

### jq 1.8.2

- **Source:** https://jqlang.github.io/jq/
- **Locations:** `tests/fixtures/jq/jq.test`, `tests/fixtures/jq/onig.test` (jq's own conformance suites, verbatim), and `tests/fixtures/jq/COPYING`
- **License:** MIT License

```text
jq is copyright (C) 2012 Stephen Dolan

Permission is hereby granted, free of charge, to any person obtaining
a copy of this software and associated documentation files (the
"Software"), to deal in the Software without restriction, including
without limitation the rights to use, copy, modify, merge, publish,
distribute, sublicense, and/or sell copies of the Software, and to
permit persons to whom the Software is furnished to do so, subject to
the following conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE
LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION
OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```

---

## Third-Party Test Fixtures

### JSONTestSuite

- **Source:** https://github.com/nst/JSONTestSuite
- **Location:** `tests/fixtures/JSONTestSuite/`
- **License:** MIT License
- **Copyright:** Copyright (c) 2016 Nicolas Seriot

```text
MIT License

Copyright (c) 2016 Nicolas Seriot

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### Vendored Official Conformance Suites & Meta-Schemas

The following upstream conformance suites and specifications are vendored under `tests/fixtures/` (each directory retains its upstream `LICENSE` / `LICENSE.md` and `UPSTREAM` provenance files where provided upstream):

- **yaml-test-suite** — https://github.com/yaml/yaml-test-suite (`tests/fixtures/yaml-test-suite/`, `data-2022-01-17` release, MIT License).
- **toml-test** — https://github.com/toml-lang/toml-test (`tests/fixtures/toml-test/`, valid/invalid cases for TOML 1.0.0 and 1.1.0, MIT License).
- **JSON-Schema-Test-Suite** — https://github.com/json-schema-org/JSON-Schema-Test-Suite (`tests/fixtures/JSON-Schema-Test-Suite/`, drafts 4, 6, 7, 2019-09, and 2020-12 plus remotes, MIT License).
- **JSON Schema Meta-Schemas** — https://json-schema.org/ / https://github.com/json-schema-org/json-schema-spec (`tests/fixtures/schema-meta/{draft4,draft6,draft7,draft2019-09,draft2020-12}/`, BSD-3-Clause / AFL-2.1 dual license, Copyright (c) JSON Schema Organization and contributors; `schema-meta/stury/` is `stury`'s own dialect schema).
- **json5-tests** — https://github.com/json5/json5-tests (`tests/fixtures/json5-tests/`, MIT License, Copyright (c) 2012-2016 Aseem Kishore and others).
- **html5lib-tests** — https://github.com/html5lib/html5lib-tests (`tests/fixtures/html5lib/{tokenizer,encoding}/`, MIT License).
- **web-platform-tests (WPT)** — https://github.com/web-platform-tests/wpt (`tests/fixtures/wpt/tree-construction/`, HTML tree-construction tests, 3-Clause BSD License).
- **CBOR RFC 8949 Appendix A Test Vectors** — https://github.com/cbor/test-vectors (`tests/fixtures/cbor/appendix_a.json`, RFC 8949 Appendix A test vectors; repository ships no LICENSE file, commit recorded in `UPSTREAM`).
- **W3C XML Conformance Test Suite** — https://www.w3.org/XML/Test/ (`tests/fixtures/xml-conformance/cases.tsv` is a test-index table derived from `xmlts20130923`, Copyright (c) W3C / OASIS / contributing test authors; upstream XML test files are not distributed in this repository and are fetched separately via `tests/fixtures/xml-conformance/fetch.py`).

---

## Vendored Benchmark Peers

### yyjson 0.13.0

- **Source:** https://github.com/ibireme/yyjson
- **Location:** `bench/vendor/yyjson/` (compiled only by the `bench/` peer benchmark harness; not linked into the `stury` library or CLI)
- **License:** MIT License
- **Copyright:** Copyright (c) 2020 YaoYuan <ibireme@gmail.com>

```text
MIT License

Copyright (c) 2020 YaoYuan <ibireme@gmail.com>

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
