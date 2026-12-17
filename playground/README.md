# The playground (`playground/`)

A static page that runs the stury command line in the browser. `make playground` compiles `src/cli/` to `wasi_wasm32` and
assembles the module, this page, and the demo files from [docs/demo/files](../docs/demo/files) into `build/playground`.
[pages.yml](../.github/workflows/pages.yml) publishes that directory to GitHub Pages on pushes to `main` (set the
repository's Pages source to "GitHub Actions").

## Running locally

```sh
make playground
python3 -m http.server 8000 -d build/playground
```

`make build-cli-wasi` needs `wasm-ld` on `PATH` and ~11 GB of memory. While editing the page, run `make playground-page`
to reassemble `build/playground` around the existing `build/stury.wasm`. `node playground/check.mjs` verifies the built
site's assets, WASI imports, and every example. Serve the directory over HTTP rather than `file://` so module fetches
and workers load.

All versioned assets (scripts, CSS, Wasm module, and demo files) sit inside one content-hashed directory referenced by
`index.html`, so cached pages never mix files across deploys.

## Files

| File | Role |
| --- | --- |
| [index.html](index.html), [playground.css](playground.css) | Page markup and styles |
| [playground.js](playground.js) | File tabs, examples, output rendering, diffs, persistence, shared links, and run timeout |
| [worker.js](worker.js) | Web Worker running scripts off the main thread |
| [shell.js](shell.js) | Subset shell for the command box (`stury` and `cat`) |
| [wasi.js](wasi.js) | In-memory WASI preview1 host covering the imports `stury.wasm` requests |
| [examples.js](examples.js) | Sidebar examples backed by files in `docs/demo/files` |
| [check.mjs](check.mjs) | Node smoke test run by `pages.yml` before deploy |

## Shell and limits

- Supports quotes, pipes, `&&`, `||`, `;`, `#` comments, `<`, `>`, `>>`, `2>`, `2>&1`, `/dev/null`, and globs (`*`,
  `?`, `[...]`). Unsupported shell syntax (`$VAR`, `$(...)`, `{a,b}`, `&`, `<<`, subshells) reports an explicit error.
- `#ex=ID` selects an example; `#z=...` encodes files and commands (capped at 1 MiB decompressed). Edits persist in
  `localStorage` per origin.
- Runs single-threaded (GitHub Pages does not send COOP/COEP headers), with no network and UTC as local time.
- Per-command timeout: 8 s (terminates and respawns the worker, preserving earlier results).
- Output caps: 2 MiB per command to screen, 4 MiB total displayed per run, 64 MiB for pipes and file redirects.
- Requires WebAssembly tail calls and SIMD128 (Chrome 112+, Firefox 121+, Safari 18.2+).
