# Security Policy

## Supported Versions

`stury` is pre-1.0. Security fixes ship on the latest `0.4.x` release line; older minor releases do not receive backports.

| Version | Supported |
| --- | --- |
| `0.4.x` (latest) | Yes |
| `< 0.4` | No |

## Reporting a Vulnerability

Please report security vulnerabilities privately through [GitHub Security Advisories](https://github.com/filip-41/stury/security/advisories/new) on `filip-41/stury`. Do not open a public issue for an unpatched vulnerability.

Include where possible:

- `stury --version` (or commit SHA) and platform/architecture
- Exact CLI flags or library entry point used
- Minimal reproducer input (or crash/sanitizer trace)
- Expected vs. actual behaviour

## Hardening & Safety Budgets for Untrusted Inputs

`stury` is designed to process untrusted files safely without network access or unbounded expansion:

- **No XXE or network fetches:** The XML parser handles internal DTD subsets only and never resolves external entities or external DTD URIs. JSON Schema `$ref` / `$schema` and XSD `xs:include` / `xs:import` never fetch remote URLs over the network (offline local mappings require `--schema-ref` and enforce path containment).
- **Sandboxed XInclude:** `--xinclude` is disabled by default. When enabled, URI schemes (`http:`, `file:`, `://`) are rejected, paths are strictly contained within the resolved base directory (including symlinks), and depth/count/size caps apply.
- **Explicit resource budgets:**
  - `--max-depth N`: container nesting limit (default `10000`).
  - `--max-memory N`: per-worker heap memory budget in bytes (`mmap`-backed input files do not count toward the heap budget; transparent input decompression defaults to a 256 MiB output cap and a 128 MiB max Zstd window).
  - `--max-nodes N`: maximum document tape node count.
  - `--max-steps N`: maximum query VM execution steps.
  - `--expansion-limit N`: caps total expanded bytes from YAML aliases and internal XML DTD entities (default `max(8 MiB, 100 * input_bytes)`).
  - `--no-file-refs`: disables SQL `FROM 'path'` file URI table loads.
- **Local socket server (`stury serve`):** Binds owner-only (`0600`), refuses to clobber non-sockets or active listeners, enforces `--max-request-bytes` (default 16 MiB), `--conn-timeout`, and `--max-conns`, and denies all file I/O unless `--allow-files` is passed (and always rejects SQL file URI sources).

## Release Verification

GitHub Release archives and Linux packages ship with `.sha256` checksums and GitHub Artifact Attestations:

```sh
gh attestation verify stury-0.4.2-linux-amd64-musl.tar.gz --repo filip-41/stury
```
