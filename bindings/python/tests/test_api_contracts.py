"""API contract and hardening tests for stury Python bindings."""

from __future__ import annotations

import datetime
import json
import pickle
from pathlib import Path

import pytest

import stury


def test_all_formats_and_caps() -> None:
    assert len(stury.FORMATS) > 0
    assert len(stury.FORMATS) == len(set(stury.FORMATS))
    for name in ("logfmt", "protobuf", "textproto", "sqlite", "markdown", "avro", "orc"):
        assert name in stury.FORMATS
    for name in stury.FORMATS:
        caps = stury.format_caps(name)
        assert caps.format == name
        assert isinstance(caps.flags, int)


def test_threadpool_rejects_zero() -> None:
    with pytest.raises(ValueError):
        stury.ThreadPool(0)
    pool = stury.ThreadPool(2)
    assert pool.max_workers >= 1
    stury.validate(b'{"a": 1}', format="json", executor=pool)


def test_extract_bytes_rejects_arbitrary_tobytes() -> None:
    class FakeBytes:
        def tobytes(self) -> bytes:
            return b"{}"

    with pytest.raises(TypeError):
        stury.validate(FakeBytes(), format="json")  # type: ignore[arg-type]


def test_read_options_rejects_unknown_key() -> None:
    with pytest.raises(stury.SturyInvalidOptionError):
        stury.validate(b'{"a": 1}', format="json", options={"bogus_key": True})  # type: ignore[typeddict-unknown-key]


def test_format_patch_merge_outline_inspect_compress_partial() -> None:
    raw = b'{"b": 2, "a": 1}'
    pretty = stury.convert(raw, to="json", from_format="json", sort_keys=True)
    assert json.loads(pretty) == {"a": 1, "b": 2}

    patched = stury.patch(raw, [{"op": "replace", "path": "/b", "value": 9}], format="json")
    assert json.loads(patched) == {"a": 1, "b": 9}

    base = b'{"a": 1, "b": 2}'
    ours = b'{"a": 10, "b": 2}'
    theirs = b'{"a": 1, "b": 20}'
    merged = stury.merge(base, ours, theirs, format="json")
    assert merged.clean is True
    assert json.loads(merged.output) == {"a": 10, "b": 20}

    conflict = stury.merge(base, b'{"a": 10, "b": 2}', b'{"a": 99, "b": 2}', format="json")
    assert conflict.clean is False
    assert len(conflict.conflicts) >= 1

    out_txt = stury.outline(b'{"service": "api", "ports": [80, 443]}', format="json", budget_bytes=1024)
    assert ".service" in out_txt

    info = stury.inspect(raw, format="json")
    assert info["format"] == "json"
    assert stury.sniff(raw).score >= 0

    comp = stury.compress(raw, codec="zstd")
    assert stury.decompress(comp, codec="auto") == raw

    parser = stury.PartialJsonParser(max_bytes=1024)
    parser.feed(b'{"k": [1, 2')
    assert parser.consumed_bytes > 0
    assert parser.is_complete is False
    snap = parser.snapshot()
    assert snap == {"k": [1, 2]}
    parser.feed(b"]}")
    parser.finish()
    assert parser.is_complete is True


def test_exception_hierarchy_and_validation_error_pickle() -> None:
    for cls in (
        stury.SturyError,
        stury.SturySyntaxError,
        stury.SturyQueryError,
        stury.SturySchemaError,
        stury.SturyValidationError,
        stury.SturyIoError,
        stury.SturyUnsupportedError,
        stury.SturyInvalidOptionError,
        stury.SturyTypeError,
        stury.SturyLimitError,
        stury.SturyCancelledError,
        stury.SturyDiffError,
        stury.SturyEditError,
        stury.SturyStorageError,
        stury.SturyBusyError,
        stury.SturyConflictError,
    ):
        assert cls.__module__ == "stury"
        assert issubclass(cls, stury.SturyError)

    assert issubclass(stury.SturyValidationError, stury.SturySchemaError)
    assert issubclass(stury.SturyBusyError, stury.SturyStorageError)
    assert issubclass(stury.SturyConflictError, stury.SturyStorageError)

    err = stury.SturyValidationError(
        "bad payload",
        [{"path": "/id", "schema_path": "/properties/id", "message": "expected int"}],
    )
    assert err.error_count() == 1
    assert err.errors()[0]["path"] == "/id"
    assert json.loads(err.json())[0]["message"] == "expected int"
    unpickled = pickle.loads(pickle.dumps(err))
    assert isinstance(unpickled, stury.SturyValidationError)
    assert unpickled.errors() == err.errors()


def test_html_rewriter_declarative_and_expired_handle() -> None:
    html = b'<html><body><a href="http://old.example">go</a><div class="ad">bye</div></body></html>'
    out = stury.rewrite_html(
        html,
        {
            "a": {"set_attrs": {"href": "https://new.example"}},
            "div.ad": {"remove": True},
        },
    )
    assert b"https://new.example" in out
    assert b"div class=\"ad\"" not in out

    leaked: list[stury.HtmlElement] = []

    def capture(el: stury.HtmlElement) -> None:
        el.set_attribute("data-seen", "1")
        leaked.append(el)

    rw = stury.HtmlRewriter()
    rw.on_element("a", capture)
    rw.write(html)
    res = rw.finish()
    assert b'data-seen="1"' in res
    assert len(leaked) == 1
    with pytest.raises(stury.SturyEditError):
        _ = leaked[0].tag_name


def test_html_rewriter_reentrancy_rejected() -> None:
    rw = stury.HtmlRewriter()

    def reenter(_el: stury.HtmlElement) -> None:
        rw.write(b"<p>nested</p>")

    rw.on_element("a", reenter)
    with pytest.raises(stury.SturyEditError):
        rw.write(b"<a href='/'>x</a>")


def test_table_arrow_c_array_gt_2048_rows() -> None:
    pa = pytest.importorskip("pyarrow")
    n = 5000
    pa_in = pa.table({"id": pa.array(range(n), type=pa.int64()), "v": pa.array([f"row_{i}_long_payload" for i in range(n)])})
    tbl = stury.from_arrow(pa_in)
    assert tbl.num_rows == n
    schema_cap, array_cap = tbl.__arrow_c_array__()

    class _Pair:
        def __arrow_c_array__(self, requested_schema=None):
            return (schema_cap, array_cap)

    pa_out = pa.record_batch(_Pair())
    assert pa_out.num_rows == n
    assert pa_out["id"][0].as_py() == 0
    assert pa_out["id"][2048].as_py() == 2048
    assert pa_out["id"][n - 1].as_py() == n - 1


def test_arrow_stream_sql_pushdown_and_projection() -> None:
    pa = pytest.importorskip("pyarrow")
    pa_in = pa.table({"id": [1, 2, 3, 4, 5], "grp": ["a", "b", "a", "b", "a"], "val": [10, 20, 30, 40, 50]})
    stream = stury.query_arrow(pa_in.to_reader(), "SELECT id, val FROM _ WHERE val >= 30 ORDER BY id")
    out = pa.table(stream)
    assert out.to_pydict() == {"id": [3, 4, 5], "val": [30, 40, 50]}

    # COUNT(*) triggers empty projection Some(&[])!
    cnt = pa.table(stury.query_arrow(pa_in.to_reader(), "SELECT COUNT(*) AS c FROM _"))
    assert cnt.to_pydict() == {"c": [5]}

    with pytest.raises(stury.SturyQueryError):
        stury.query_arrow(pa_in.to_reader(), "SELECT id FROM _ WHERE id = $missing")

    # __arrow_c_array__-only object (no __arrow_c_stream__) must work cleanly in query_arrow() & outline()
    rb = pa_in.to_batches()[0]

    class _ArrayOnly:
        def __arrow_c_array__(self, requested_schema=None):
            return rb.__arrow_c_array__(requested_schema)

    arr_out = pa.table(stury.query_arrow(_ArrayOnly(), "SELECT id FROM _ WHERE val = $v", params={"v": 40}))
    assert arr_out.to_pydict() == {"id": [4]}
    assert "id" in stury.outline(_ArrayOnly())

    # Multi-table dict[str, source] SQL query via query_arrow(..., lang="sql")
    rhs = pa.table({"grp": ["a", "b"], "label": ["alpha", "beta"]})
    joined = pa.table(
        stury.query_arrow(
            {"lhs": pa_in.to_reader(), "rhs": rhs},
            "SELECT lhs.id, rhs.label FROM lhs JOIN rhs ON lhs.grp = rhs.grp WHERE lhs.id <= 2 ORDER BY lhs.id",
        )
    )
    assert joined.to_pydict() == {"id": [1, 2], "label": ["alpha", "beta"]}

    # query_arrow() forwards params on BytesLike SQL queries too
    csv_out = pa.table(
        stury.query_arrow(b"id,v\n1,10\n2,20\n", "SELECT v FROM _ WHERE id = $id", format="csv", params={"id": 2})
    )
    assert csv_out.to_pydict() == {"v": [20]}


def test_named_timezone_roundtrip() -> None:
    pa = pytest.importorskip("pyarrow")
    ts = datetime.datetime(2025, 7, 4, 15, 30, 0, tzinfo=datetime.timezone.utc)
    pa_in = pa.table(
        {
            "ts": pa.array([ts], type=pa.timestamp("us", tz="America/New_York")),
            "ts_off": pa.array([ts], type=pa.timestamp("us", tz="+02:00")),
        }
    )
    tbl = stury.from_arrow(pa_in)
    pa_out = pa.table(tbl)
    assert pa_out.schema.field("ts").type.tz == "America/New_York"
    assert pa_out.schema.field("ts_off").type.tz == "+02:00"
    rows = tbl.to_pylist()
    assert str(rows[0]["ts"].tzinfo) == "America/New_York"
    assert rows[0]["ts_off"].utcoffset() == datetime.timedelta(hours=2)


def test_db_refresh_and_busy_timeout(tmp_path: Path) -> None:
    db_dir = tmp_path / "refresh.dbsty"
    with stury.open_db(db_dir, create=True, busy_timeout_ms=500) as rw:
        with rw.write() as w:
            w.create_table("kv", [{"name": "k", "type": "int64", "pk": True}, {"name": "v", "type": "utf8"}])
            w.put("kv", {"k": 1, "v": "a"})
        with stury.open_db(db_dir, create=False, read_only=True, busy_timeout_ms=500) as ro:
            assert ro.refresh() is False
            with rw.write() as w2:
                w2.put("kv", {"k": 2, "v": "b"})
            assert ro.refresh() is True
            with ro.read() as r:
                assert r.get("kv", 2) == {"k": 2, "v": "b"}
