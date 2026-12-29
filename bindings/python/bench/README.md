# Python Benchmarks (`stury.Model` & Arrow PyCapsule)

Measures `stury` Python bindings against optional peers (`pydantic`, `msgspec`, `orjson`, `jsonschema`, `pyarrow`, `polars`, `duckdb`). Missing optional peer packages are skipped cleanly.

## Run

```sh
maturin develop --release --manifest-path bindings/python/Cargo.toml
python3 bindings/python/bench/bench_python.py --rows 100000 --rounds 7 --json bench-python.json
```

Note that `stury.validate` performs syntax-only SIMD validation with zero object allocation, whereas `json.loads`, `orjson.loads`, and `msgspec.json.decode` materialize Python objects.
