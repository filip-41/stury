"""Tests for `stury.Model` and `stury.TypeAdapter`."""

from __future__ import annotations

import dataclasses
import datetime
import decimal
import enum
import gc
import pickle
import uuid
from pathlib import Path
from typing import Annotated, Any, Literal, TypedDict, Union

import pytest
import stury
from stury import (
    AliasChoices,
    AliasPath,
    ConfigDict,
    Field,
    Model,
    SturySchemaError,
    SturyTypeError,
    SturyValidationError,
    TypeAdapter,
    computed_field,
    field_serializer,
    field_validator,
    model_serializer,
    model_validator,
)


class Color(enum.Enum):
    RED = "red"
    BLUE = "blue"


class Status(enum.IntEnum):
    OK = 200
    NOT_FOUND = 404


class User(Model):
    id: int = Field(gt=0)
    name: str = Field(min_length=1, max_length=64)
    email: str = Field(format="email")
    active: bool = True
    tags: list[str] = Field(default_factory=list)


class FrozenUser(Model):
    model_config: ConfigDict = {"frozen": True, "extra": "forbid"}
    id: int
    name: str


def test_model_basic_validate_json_and_dump() -> None:
    u = User.model_validate_json(b'{"id": 1, "name": "Alice", "email": "alice@example.com"}')
    assert u.id == 1
    assert u.name == "Alice"
    assert u.active is True
    assert u.tags == []
    assert u.model_fields_set == {"id", "name", "email"}

    d = u.model_dump()
    assert d == {
        "id": 1,
        "name": "Alice",
        "email": "alice@example.com",
        "active": True,
        "tags": [],
    }
    d_unset = u.model_dump(exclude_unset=True)
    assert set(d_unset.keys()) == {"id", "name", "email"}

    raw = u.model_dump_bytes("json")
    assert b'"alice@example.com"' in raw
    u2 = User.model_validate_json(raw)
    assert u == u2


def test_model_default_mutable_and_frozen_opt_in() -> None:
    u = User(id=1, name="Bob", email="bob@example.com")
    u.name = "Bobby"
    assert u.name == "Bobby"

    fu = FrozenUser(id=1, name="Immutable")
    with pytest.raises(AttributeError):
        fu.name = "Nope"  # type: ignore[misc]
    assert hash(fu) == hash(FrozenUser(id=1, name="Immutable"))


def test_bool_before_int_and_datetime_before_date() -> None:
    class StrictKinds(Model):
        model_config: ConfigDict = {"strict": True}
        count: int
        flag: bool
        day: datetime.date
        ts: datetime.datetime

    now = datetime.datetime(2026, 12, 28, 12, 0, tzinfo=datetime.timezone.utc)
    sk = StrictKinds(count=7, flag=True, day=datetime.date(2026, 12, 28), ts=now)
    assert sk.count == 7 and type(sk.count) is int
    assert sk.flag is True

    with pytest.raises(SturyValidationError) as exc_info:
        StrictKinds(count=True, flag=True, day=now, ts=now)
    err = exc_info.value
    assert isinstance(err, SturySchemaError)
    assert err.error_count() >= 2
    locs = [e["loc"] for e in err.errors()]
    assert ("count",) in locs
    assert ("day",) in locs


def test_validation_error_structured_and_pickle() -> None:
    with pytest.raises(SturyValidationError) as exc_info:
        User.model_validate_json(b'{"id": -5, "name": "", "email": "not-an-email"}')
    err = exc_info.value
    assert err.error_count() >= 3
    for item in err.errors():
        assert {"loc", "type", "msg", "input"} <= set(item.keys())
    roundtrip = pickle.loads(pickle.dumps(err))
    assert roundtrip.error_count() == err.error_count()
    assert roundtrip.errors() == err.errors()


def test_exact_decimal_and_big_int_roundtrip() -> None:
    class Precise(Model):
        amount: decimal.Decimal
        huge: int

    dec_str = "1234567890123456789012345678901234567890.123456789012345"  # > 38 digits
    big_int = 1 << 200  # > 128 bits
    payload = f'{{"amount": {dec_str}, "huge": {big_int}}}'.encode()
    p = Precise.model_validate_json(payload)
    assert str(p.amount) == dec_str
    assert p.huge == big_int

    dumped = p.model_dump_bytes("json")
    assert dec_str.encode() in dumped
    assert str(big_int).encode() in dumped

    # Non-JSON writers explicitly reject >38-digit Decimal and >128-bit int.
    with pytest.raises(SturyTypeError):
        p.model_dump_bytes("yaml")


def test_decimal_huge_exponent_no_oom() -> None:
    class Sci(Model):
        val: decimal.Decimal

    s = Sci(val=decimal.Decimal("1e100000000"))
    out = s.model_dump_bytes("json")
    assert b"1E+100000000" in out or b"1e+100000000" in out


def test_duplicate_keys_and_escaped_extra_seen() -> None:
    class RefuseExtra(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse", "extra": "ignore"}
        a: int

    # Escaped duplicate unknown key "\u0066oo" and "foo" must collide!
    with pytest.raises(SturyValidationError) as exc_info:
        RefuseExtra.model_validate_json(br'{"a": 1, "foo": 2, "\u0066oo": 3}')
    assert any(e["type"] == "duplicate_key" for e in exc_info.value.errors())

    # Duplicate known key with last wins defers errors/hooks until on_close.
    calls: list[int] = []

    class LastWins(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        x: int = Field(gt=0)

        @field_validator("x", mode="after")
        @classmethod
        def record(cls, v: int) -> int:
            calls.append(v)
            return v

    lw = LastWins.model_validate_json(b'{"x": -99, "x": 42}')
    assert lw.x == 42
    assert calls == [42]

    class FirstWins(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        x: int

    fw = FirstWins.model_validate_json(b'{"x": 1, "x": 99}')
    assert fw.x == 1


def test_alias_choices_and_alias_path() -> None:
    class Aliased(Model):
        name: str = Field(validation_alias=AliasChoices("full_name", "name"))
        city: str = Field(validation_alias=AliasPath("addr", "city"))

    a = Aliased.model_validate_json(
        b'{"name": "low", "full_name": "high", "addr": {"city": "Zurich"}}'
    )
    assert a.name == "high"
    assert a.city == "Zurich"


def test_mutable_bytearray_and_memoryview_inputs() -> None:
    buf = bytearray(b'{"id": 9, "name": "Mv", "email": "mv@example.com"}')
    u1 = User.model_validate_json(buf)
    u2 = User.model_validate_json(memoryview(buf))
    assert u1 == u2 and u1.id == 9


def test_ndjson_and_yaml_and_toml_paths() -> None:
    ndjson = (
        b'{"id": 1, "name": "A", "email": "a@example.com"}\n'
        b'{"id": 2, "name": "B", "email": "b@example.com"}\n'
    )
    users = User.model_validate_many(ndjson, format="ndjson")
    assert [u.id for u in users] == [1, 2]

    yaml_doc = b"id: 3\nname: Carol\nemail: carol@example.com\n"
    u_yaml = User.model_validate_bytes(yaml_doc, format="yaml")
    assert u_yaml.id == 3 and u_yaml.name == "Carol"

    toml_doc = b'id = 4\nname = "Dan"\nemail = "dan@example.com"\n'
    u_toml = User.model_validate_bytes(toml_doc, format="toml")
    assert u_toml.id == 4 and u_toml.name == "Dan"


def test_unions_discriminated_validators_serializers_computed() -> None:
    class Cat(Model):
        kind: Literal["cat"]
        meows: bool

    class Dog(Model):
        kind: Literal["dog"]
        barks: bool

    class PetBox(Model):
        pet: Annotated[Cat | Dog, Field(discriminator="kind")]

    # Out-of-order discriminator field.
    pb = PetBox.model_validate_json(b'{"pet": {"meows": true, "kind": "cat"}}')
    assert isinstance(pb.pet, Cat) and pb.pet.meows is True

    class Item(Model):
        price: int
        qty: int

        @computed_field
        @property
        def total(self) -> int:
            return self.price * self.qty

        @field_serializer("price", when_used="json")
        def fmt_price(self, v: int) -> str:
            return f"${v}"

    it = Item(price=10, qty=3)
    assert it.total == 30
    assert it.model_dump(mode="json") == {"price": "$10", "qty": 3, "total": 30}


def test_json_schema_and_format_compile_check() -> None:
    schema = User.model_json_schema()
    assert schema["$schema"] == "https://json-schema.org/draft/2020-12/schema"
    assert schema["properties"]["email"]["format"] == "email"
    assert set(schema["required"]) >= {"id", "name", "email"}

    with pytest.raises(stury.SturyInvalidOptionError):

        class BadFmt(Model):
            x: str = Field(format="totally-not-a-format")


def test_type_adapter_and_rich_scalars() -> None:
    ta = TypeAdapter(list[uuid.UUID])
    uid = "12345678-1234-5678-1234-567812345678"
    res = ta.validate_json(f'["{uid}"]'.encode())
    assert res == [uuid.UUID(uid)]

    class TD(TypedDict):
        a: int
        b: str

    @dataclasses.dataclass
    class DC:
        x: int
        y: Path

    assert TypeAdapter(TD).validate_json(b'{"a": 1, "b": "ok"}') == {"a": 1, "b": "ok"}
    dc = TypeAdapter(DC).validate_json(b'{"x": 2, "y": "/tmp/a"}')
    assert dc.x == 2 and dc.y == Path("/tmp/a")

    assert TypeAdapter(Color).validate_json(b'"red"') is Color.RED
    assert TypeAdapter(Status).validate_json(b"200") is Status.OK


def test_model_rebuild_forward_ref_and_gc() -> None:
    class Node(Model):
        val: int
        child: "Node | None" = None

    Node.model_rebuild(_types_namespace={"Node": Node})
    n = Node.model_validate_json(b'{"val": 1, "child": {"val": 2}}')
    assert n.val == 1 and n.child is not None and n.child.val == 2

    # Verify cyclic GC traverses/clears `_ModelBase` cleanly.
    a = Node(val=1)
    a.child = a
    del a
    gc.collect()


def test_frozen_pickle_tuples_dict_keys_and_xml_decoding() -> None:
    # 1. Frozen pickle roundtrip preserves `is_frozen=True` and hashability.
    fu = FrozenUser(id=7, name="StayFrozen")
    fu_rt = pickle.loads(pickle.dumps(fu))
    assert fu_rt == fu
    assert hash(fu_rt) == hash(fu)
    with pytest.raises(AttributeError):
        fu_rt.name = "Mutated"  # type: ignore[misc]

    # 2. Nested models & TypeAdapter items retain their own `_CompiledModel`.
    class Inner(Model):
        v: int

    class Outer(Model):
        inner: Inner

    o = Outer.model_validate_json(b'{"inner": {"v": 42}}')
    assert o.inner.model_dump() == {"v": 42}
    items = TypeAdapter(list[Inner]).validate_json(b'[{"v": 1}, {"v": 2}]')
    assert [it.model_dump() for it in items] == [{"v": 1}, {"v": 2}]

    # 3. Wrap model_serializer calls real default dump and propagates exceptions.
    class Wrapped(Model):
        x: int

        @model_serializer(mode="wrap")
        def ser(self, handler):
            base = handler()
            return {"wrapped": base}

    assert Wrapped(x=5).model_dump() == {"wrapped": {"x": 5}}

    # 4. Fixed-length tuple rejects trailing elements in the DemandSink JSON path.
    class Pair(Model):
        p: tuple[int, str]

    with pytest.raises(SturyValidationError):
        Pair.model_validate_json(b'{"p": [1, "a", "extra"]}')

    # 5. Dict key validation on the DemandSink JSON path.
    class IntMap(Model):
        m: dict[int, str]

    assert IntMap.model_validate_json(b'{"m": {"1": "one"}}').m == {1: "one"}

    # 6. SmartUnion preserves strict=True (never coerces on strict model).
    class StrictUnion(Model):
        model_config: ConfigDict = {"strict": True}
        v: int | str

    assert StrictUnion.model_validate_json(b'{"v": 3}').v == 3
    with pytest.raises(SturyValidationError):
        StrictUnion(v=True)

    # 7. Duplicate alias under `duplicate_keys="refuse"` catches duplicate `"b"`.
    class RefuseAlias(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        val: int = Field(validation_alias=AliasChoices("a", "b"))

    with pytest.raises(SturyValidationError):
        RefuseAlias.model_validate_json(b'{"a": 1, "b": 2, "b": 3}')

    # 8. Wrong container overwritten under `last` succeeds; standalone reports `int_type`.
    class NumBox(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        x: int

    assert NumBox.model_validate_json(b'{"x": [1, 2], "x": 42}').x == 42
    with pytest.raises(SturyValidationError) as exc_info:
        NumBox.model_validate_json(b'{"x": [1, 2]}')
    assert any(e["type"] == "int_type" for e in exc_info.value.errors())

    # 9. Recursive root JSON Schema uses `"#"` (no dangling `$defs` ref).
    class Tree(Model):
        val: int
        next: "Tree | None" = None

    Tree.model_rebuild(_types_namespace={"Tree": Tree})
    js = Tree.model_json_schema()
    assert "$defs" not in js or "Tree" in js["$defs"]

    # 10. Generic `Model` specialization via PEP 560 `__class_getitem__`.
    from typing import Generic, TypeVar

    T = TypeVar("T")

    class Box(Model, Generic[T]):
        item: T

    IntBox = Box[int]
    assert IntBox.model_validate_json(b'{"item": 12}').item == 12

    # 11. Float-to-int exactness (no saturation) & `NumText("1.0")` coercion.
    class BigNum(Model):
        n: int

    bn = BigNum.model_validate_json(b'{"n": 1e30}')
    assert bn.n == int(1e30)
    assert BigNum.model_validate_json(b'{"n": 1.0}').n == 1

    # 12. `by_alias=True` prefers `serialization_alias`/`alias` over `validation_alias`.
    class SerAlias(Model):
        name: str = Field(validation_alias="in_name", serialization_alias="out_name")

    sa = SerAlias.model_validate_json(b'{"in_name": "Ada"}')
    assert sa.model_dump(by_alias=True) == {"out_name": "Ada"}

    # 13. Non-JSON `model_dump_bytes` preserves `bytes` and rejects >38-digit Decimal.
    class BinModel(Model):
        data: bytes

    assert isinstance(BinModel(data=b"\x01\x02").model_dump_bytes("cbor"), bytes)

    # 14. Field named `is_frozen` never collides with `Model.__new__`.
    class Ice(Model):
        is_frozen: bool
        temp: int

    ice = Ice(is_frozen=True, temp=-5)
    assert ice.is_frozen is True and ice.temp == -5

    # 15. TreeTape/CapturedVal path XML `Document`/`Element` decoding (attributes + repeated tags).
    class XmlItem(Model):
        name: str

    class XmlRoot(Model):
        item: list[XmlItem]

    xr = XmlRoot.model_validate_bytes(
        b"<root><item><name>a</name></item><item><name>b</name></item></root>",
        format="xml",
    )
    assert [it.name for it in xr.item] == ["a", "b"]

    # 16. Invalid-but-present required field emits no spurious `missing` error.
    class Person(Model):
        age: int

    with pytest.raises(SturyValidationError) as exc_p1:
        Person(age="bad")
    assert all(e["type"] != "missing" for e in exc_p1.value.errors())

    with pytest.raises(SturyValidationError) as exc_p2:
        Person.model_validate({"age": "bad"})
    assert all(e["type"] != "missing" for e in exc_p2.value.errors())


def test_decimal_timedelta_inf_nan_and_model_validator() -> None:
    # Exact Decimal comparisons (beyond f64 range/precision) + multiple_of + NaN/sNaN.
    class DecModel(Model):
        model_config: ConfigDict = {"allow_inf_nan": True}
        pos: decimal.Decimal = Field(gt=0, lt=float("inf"))
        hi: decimal.Decimal = Field(gt=10)
        step: decimal.Decimal = Field(ge=0.1, multiple_of=0.5)

    dm = DecModel(
        pos=decimal.Decimal("1e-500"),
        hi=decimal.Decimal("10.000000000000000000001"),
        step=decimal.Decimal("10.5"),
    )
    assert dm.pos == decimal.Decimal("1e-500")
    assert DecModel(
        pos=decimal.Decimal("1e500"),
        hi=decimal.Decimal("11"),
        step=decimal.Decimal("0.5"),
    ).step == decimal.Decimal("0.5")
    assert "exclusiveMaximum" not in DecModel.model_json_schema()["properties"]["pos"]

    class MultModel(Model):
        m1: decimal.Decimal = Field(multiple_of=1)
        m3: decimal.Decimal = Field(multiple_of=3)
        m_half: decimal.Decimal = Field(multiple_of=0.5)

    for big in (decimal.Decimal("1e28"), decimal.Decimal("1e500")):
        assert MultModel(m1=big, m3=decimal.Decimal("3"), m_half=big).m1 == big
    with pytest.raises(SturyValidationError):
        MultModel(
            m1=decimal.Decimal("1"),
            m3=decimal.Decimal("1e500"),
            m_half=decimal.Decimal("0.5"),
        )
    with decimal.localcontext() as ctx:
        ctx.prec = 2
        assert MultModel(
            m1=decimal.Decimal("100"),
            m3=decimal.Decimal("3"),
            m_half=decimal.Decimal("0.5"),
        ).m1 == decimal.Decimal("100")
    with pytest.raises(SturyValidationError):
        DecModel(
            pos=decimal.Decimal("NaN"),
            hi=decimal.Decimal("11"),
            step=decimal.Decimal("1.0"),
        )
    with pytest.raises(SturyValidationError):
        DecModel(
            pos=decimal.Decimal("sNaN"),
            hi=decimal.Decimal("11"),
            step=decimal.Decimal("1.0"),
        )
    with pytest.raises(SturyValidationError):
        DecModel(
            pos=decimal.Decimal("1"),
            hi=decimal.Decimal("11"),
            step=decimal.Decimal("1.2"),
        )

    # TimeDelta rejects non-finite and out-of-range numeric inputs cleanly.
    class DurModel(Model):
        d: datetime.timedelta

    assert DurModel.model_validate_json(b'{"d": 12}').d == datetime.timedelta(seconds=12)
    for bad in (float("inf"), float("nan"), 10**20, 10**400):
        with pytest.raises(SturyValidationError) as exc_td:
            DurModel(d=bad)
        assert exc_td.value.errors()[0]["type"] == "time_delta_parsing"
    for raw in (b'{"d": 1e20}', b'{"d": 18446744073709551615}'):
        with pytest.raises(SturyValidationError) as exc_td_j:
            DurModel.model_validate_json(raw)
        assert exc_td_j.value.errors()[0]["type"] == "time_delta_parsing"

    # allow_inf_nan=False enforced in json_mode dump and non-JSON model_dump_bytes.
    class FloatModel(Model):
        x: float

    fm = FloatModel(x=float("inf"))
    with pytest.raises(SturyTypeError):
        stury._stury._dump_model_py(fm, json_mode=True, allow_inf_nan=False)
    with pytest.raises(SturyTypeError):
        fm.model_dump_json(allow_inf_nan=False)
    with pytest.raises(SturyTypeError):
        fm.model_dump_bytes("cbor", allow_inf_nan=False)

    # @model_validator smoke test (exercises imported decorator).
    class OrderedRange(Model):
        lo: int
        hi: int

        @model_validator(mode="after")
        def _check(self) -> OrderedRange:
            if self.lo > self.hi:
                raise ValueError("lo must be <= hi")
            return self

    assert OrderedRange(lo=1, hi=2).lo == 1
    with pytest.raises(SturyValidationError):
        OrderedRange(lo=5, hi=2)


def test_dict_keys_unions_strict_float_aliases_and_arrow_types() -> None:
    import sys
    import types
    import uuid

    # 1. dict[int, str], dict[UUID, int], etc. validate non-string Python dict keys.
    class DictKeyModel(Model):
        by_int: dict[int, str]
        by_uuid: dict[uuid.UUID, int]

    uid = uuid.uuid4()
    dkm = DictKeyModel(by_int={1: "a", 2: "b"}, by_uuid={uid: 42})
    assert dkm.by_int == {1: "a", 2: "b"}
    assert dkm.by_uuid == {uid: 42}
    with pytest.raises(SturyValidationError):
        DictKeyModel(by_int={"not_int": "a"}, by_uuid={})

    # 2. SmartUnion prefers ModelA (fields_set_count > 0) over dict[str, Any] even when dict comes later.
    class ModelA(Model):
        x: int
        y: str = "d"

    ta_union = TypeAdapter(Union[ModelA, dict[str, Any]])
    assert isinstance(ta_union.validate_python({"x": 1, "y": "ok"}), ModelA)
    assert isinstance(ta_union.validate_json(b'{"x": 1, "y": "ok"}'), ModelA)
    ta_union_rev = TypeAdapter(Union[dict[str, Any], ModelA])
    assert isinstance(ta_union_rev.validate_python({"x": 1, "y": "ok"}), ModelA)
    assert isinstance(ta_union_rev.validate_json(b'{"x": 1, "y": "ok"}'), ModelA)

    # 3. float subclass accepted in strict=True mode (matching int and str subclasses).
    class MyFloat(float):
        pass

    class StrictFloatModel(Model):
        model_config: ConfigDict = {"strict": True}
        x: float

    sfm = StrictFloatModel(x=MyFloat(3.5))
    assert sfm.x == 3.5

    # 4. DiscriminatedUnion restricts Python tag extraction to str/int/bool (rejects None/list/dict).
    class Cat(Model):
        kind: Literal["cat"]
        meow: bool

    class Dog(Model):
        kind: Literal["dog"]
        bark: bool

    ta_disc = TypeAdapter(Annotated[Union[Cat, Dog], Field(discriminator="kind")])
    assert isinstance(ta_disc.validate_python({"kind": "cat", "meow": True}), Cat)
    for bad_tag in (None, ["cat"], {"a": 1}):
        with pytest.raises(SturyValidationError) as exc_d:
            ta_disc.validate_python({"kind": bad_tag, "meow": True})
        assert exc_d.value.errors()[0]["type"] == "union_tag_not_found"

    # 5. Overwritten lower-priority aliases on PyDict do not fire hooks.
    seen_vals: list[Any] = []

    class AliasHookModel(Model):
        x: int = Field(validation_alias=AliasChoices("primary", "fallback"))

        @field_validator("x", mode="before")
        @classmethod
        def _record(cls, v: Any) -> Any:
            seen_vals.append(v)
            return v

    ahm = AliasHookModel.model_validate({"fallback": "bad_never_used", "primary": 7})
    assert ahm.x == 7
    assert seen_vals == [7]

    # 6. `from __future__ import annotations` without `ConfigDict` imported in user module.
    mod_name = "_stury_test_no_cfgdict_mod"
    fake_mod = types.ModuleType(mod_name)
    sys.modules[mod_name] = fake_mod
    try:
        code = (
            "from __future__ import annotations\n"
            "from stury import Model\n"
            "class NoCfgDict(Model):\n"
            "    a: int\n"
            "    b: str = 'hi'\n"
            "def make_local():\n"
            "    class LocalBox(Model):\n"
            "        v: int\n"
            "    return LocalBox\n"
        )
        exec(code, fake_mod.__dict__)
        inst = fake_mod.NoCfgDict(a=42)
        assert inst.a == 42 and inst.b == "hi"
        local_cls = fake_mod.make_local()
        assert local_cls(v=9).v == 9
    finally:
        sys.modules.pop(mod_name, None)

    # 7. Arrow int8 ("c") dictionary key_bits and unnamed top-level Arrow struct column fallback.
    try:
        import pyarrow as pa
    except ImportError:
        pa = None
    if pa is not None:
        dict_arr = pa.DictionaryArray.from_arrays(
            pa.array([0, 1, 0], type=pa.int8()),
            pa.array(["foo", "bar"], type=pa.string()),
        )
        tbl = pa.table({"k": dict_arr})

        class DictArrowModel(Model):
            k: str

        rows = DictArrowModel.model_validate_many(tbl)
        assert [r.k for r in rows] == ["foo", "bar", "foo"]
        assert stury.sql(tbl, "select k from _").read_all().to_pylist() == [
            {"k": "foo"},
            {"k": "bar"},
            {"k": "foo"},
        ]

        # Unnamed top-level Arrow struct field falls back to col_0.
        unnamed_struct = pa.struct([pa.field("", pa.int64())])
        batch = pa.record_batch([pa.array([1, 2], type=pa.int64())], schema=pa.schema(unnamed_struct))
        reader = pa.RecordBatchReader.from_batches(batch.schema, [batch])
        assert stury.sql(reader, "select col_0 from _").read_all().to_pylist() == [{"col_0": 1}, {"col_0": 2}]
        assert stury.sql(batch, "select col_0 from _").read_all().to_pylist() == [{"col_0": 1}, {"col_0": 2}]

        # Zero-batch RecordBatchReader preserves schema and produces empty output.
        empty_schema = pa.schema([pa.field("col_0", pa.int64())])
        empty_reader = pa.RecordBatchReader.from_batches(empty_schema, [])
        assert stury.sql(empty_reader, "select col_0 from _").read_all().to_pylist() == []

    # Nested Variant Array/Object decoding through stury.query_arrow -> model_validate_many.
    vtbl = stury.query_arrow(
        b'{"v": {"nums": [1, 2], "ok": true}}\n{"v": [3, "x"]}\n',
        "select v from _",
        lang="sql",
        format="ndjson",
    )

    class VarRow(Model):
        v: Any

    vrows = VarRow.model_validate_many(vtbl)
    assert vrows[0].v == {"nums": [1, 2], "ok": True}
    assert vrows[1].v == [3, "x"]


def test_cycle_detection_and_nested_local_models() -> None:
    import sys
    import types

    # 1. Self-referential Python dict raises recursion_loop (not SturyLimitError).
    class Node(Model):
        value: int
        child: Node

    self_ref: dict[str, Any] = {"value": 1}
    self_ref["child"] = self_ref
    with pytest.raises(SturyValidationError) as exc_cycle:
        Node.model_validate(self_ref)
    assert any(err["type"] == "recursion_loop" for err in exc_cycle.value.errors())

    # 2. Nested function-local Leaf -> Mid -> Root under `from __future__ import annotations`.
    mod_name = "_stury_test_nested_local_models_mod"
    fake_mod = types.ModuleType(mod_name)
    sys.modules[mod_name] = fake_mod
    try:
        code = (
            "from __future__ import annotations\n"
            "from stury import Model\n"
            "def make_nested():\n"
            "    class Leaf(Model):\n"
            "        v: int\n"
            "    class Mid(Model):\n"
            "        leaf: Leaf\n"
            "    class Root(Model):\n"
            "        mid: Mid\n"
            "    return Root\n"
        )
        exec(code, fake_mod.__dict__)
        Root = fake_mod.make_nested()
        r = Root.model_validate({"mid": {"leaf": {"v": 7}}})
        assert r.mid.leaf.v == 7
    finally:
        sys.modules.pop(mod_name, None)


def test_lexical_scoping_dict_duplicates_and_variant_schema() -> None:
    import datetime
    import sys
    import types

    from stury import field_validator

    # Lexical localns scoping, self-name precedence, and discriminated union arm localns.
    mod_name = "_stury_test_lexical_scope_mod"
    fake_mod = types.ModuleType(mod_name)
    sys.modules[mod_name] = fake_mod
    try:
        code = (
            "from __future__ import annotations\n"
            "from datetime import date\n"
            "from typing import Annotated, Literal, Optional, Union\n"
            "from stury import Field, Model\n"
            "class ModChild(Model):\n"
            "    d: date\n"
            "def make_shadowed_local():\n"
            "    date = 'oops'\n"
            "    class Outer(Model):\n"
            "        child: ModChild\n"
            "    return Outer\n"
            "def make_self_shadow():\n"
            "    class Tree(Model):\n"
            "        x: int\n"
            "    old_tree = Tree\n"
            "    class Tree(Model):\n"
            "        y: int\n"
            "        child: Optional[Tree] = None\n"
            "    return old_tree, Tree\n"
            "def make_local_disc():\n"
            "    CatTag = Literal['cat']\n"
            "    DogTag = Literal['dog']\n"
            "    class Cat(Model):\n"
            "        kind: CatTag\n"
            "        lives: int\n"
            "    class Dog(Model):\n"
            "        kind: DogTag\n"
            "        bark: bool\n"
            "    class PetOwner(Model):\n"
            "        pet: Annotated[Union[Cat, Dog], Field(discriminator='kind')]\n"
            "    return PetOwner, Cat, Dog\n"
        )
        exec(code, fake_mod.__dict__)

        Outer = fake_mod.make_shadowed_local()
        parsed = Outer.model_validate({"child": {"d": "2026-01-15"}})
        assert parsed.child.d == datetime.date(2026, 1, 15)
        with pytest.raises(SturyValidationError):
            Outer.model_validate({"child": {"d": "not-a-date"}})

        _, NewTree = fake_mod.make_self_shadow()
        t = NewTree.model_validate({"y": 1, "child": {"y": 2}})
        assert t.y == 1 and t.child is not None and t.child.y == 2

        PetOwner, Cat, Dog = fake_mod.make_local_disc()
        owner_c = PetOwner.model_validate({"pet": {"kind": "cat", "lives": 9}})
        owner_d = PetOwner.model_validate({"pet": {"kind": "dog", "bark": True}})
        assert isinstance(owner_c.pet, Cat) and owner_c.pet.lives == 9
        assert isinstance(owner_d.pet, Dog) and owner_d.pet.bark is True
    finally:
        sys.modules.pop(mod_name, None)

    # Shadowed duplicate keys in CapturedVal dict do not fire hooks or corrupt SmartUnion scores.
    seen_last: list[int] = []

    class ScoredLast(Model):
        model_config = {"duplicate_keys": "last"}
        v: int

        @field_validator("v")
        @classmethod
        def _track(cls, v: int) -> int:
            seen_last.append(v)
            return v

    class BagLast(Model):
        model_config = {"duplicate_keys": "last"}
        items: Union[dict[str, ScoredLast], list[int]]

    bag_l = BagLast.model_validate_json(b'{"items": {"a": {"v": 1}, "a": {"v": 2}}}')
    assert isinstance(bag_l.items, dict) and bag_l.items["a"].v == 2
    assert seen_last == [2]

    seen_first: list[int] = []

    class ScoredFirst(Model):
        model_config = {"duplicate_keys": "first"}
        v: int

        @field_validator("v")
        @classmethod
        def _track(cls, v: int) -> int:
            seen_first.append(v)
            return v

    class BagFirst(Model):
        model_config = {"duplicate_keys": "first"}
        items: Union[dict[str, ScoredFirst], list[int]]

    bag_f = BagFirst.model_validate_json(b'{"items": {"a": {"v": 1}, "a": {"v": 2}}}')
    assert isinstance(bag_f.items, dict) and bag_f.items["a"].v == 1
    assert seen_first == [1]

    class BagRefuse(Model):
        model_config = {"duplicate_keys": "refuse"}
        items: Union[dict[str, ScoredFirst], list[int]]

    with pytest.raises(SturyValidationError):
        BagRefuse.model_validate_json(b'{"items": {"a": {"v": 1}, "a": {"v": 2}}}')

    # Reject dictionary-encoded, non-binary, or top-level arrow.parquet.variant schemas.
    try:
        import pyarrow as pa
    except ImportError:
        pa = None
    if pa is not None:
        dict_bin = pa.DictionaryArray.from_arrays(
            pa.array([0], type=pa.int8()),
            pa.array([b"\x01\x00"], type=pa.binary()),
        )
        struct_arr = pa.StructArray.from_arrays(
            [dict_bin, pa.array([b"\x00"], type=pa.binary())],
            names=["metadata", "value"],
        )
        schema = pa.schema(
            [
                pa.field(
                    "v",
                    struct_arr.type,
                    metadata={b"ARROW:extension:name": b"arrow.parquet.variant"},
                )
            ]
        )
        tbl = pa.table({"v": struct_arr}, schema=schema)
        with pytest.raises(stury.SturyError, match="must not be dictionary-encoded"):
            stury.sql(tbl, "select v from _")

        non_bin_arr = pa.StructArray.from_arrays(
            [pa.array(["meta"], type=pa.string()), pa.array([b"\x00"], type=pa.binary())],
            names=["metadata", "value"],
        )
        non_bin_schema = pa.schema(
            [
                pa.field(
                    "v",
                    non_bin_arr.type,
                    metadata={b"ARROW:extension:name": b"arrow.parquet.variant"},
                )
            ]
        )
        non_bin_tbl = pa.table({"v": non_bin_arr}, schema=non_bin_schema)
        with pytest.raises(stury.SturyError, match="must be binary"):
            stury.sql(non_bin_tbl, "select v from _")

        valid_var_arr = pa.StructArray.from_arrays(
            [pa.array([b"\x01\x00"], type=pa.binary()), pa.array([b"\x00"], type=pa.binary())],
            names=["metadata", "value"],
        )
        top_var_schema = pa.schema(
            valid_var_arr.type,
            metadata={b"ARROW:extension:name": b"arrow.parquet.variant"},
        )
        top_var_batch = pa.RecordBatch.from_arrays(
            [pa.array([b"\x01\x00"], type=pa.binary()), pa.array([b"\x00"], type=pa.binary())],
            schema=top_var_schema,
        )
        with pytest.raises(stury.SturyError, match="top-level arrow.parquet.variant"):
            stury.sql(top_var_batch, "select * from _")


def test_qualname_guard_wrap_handler_gc_and_dict_last_hooks() -> None:
    import gc
    import types
    import weakref

    from stury.models import _local_scope_prefix

    # Non-str __qualname__ safely returns None.
    assert _local_scope_prefix(types.SimpleNamespace(__qualname__=123)) is None  # type: ignore[arg-type]

    # Wrap validator creating a real reference cycle through _NodeValidatorHandler is collected by GC.
    class _Box:
        pass

    box_ref: list[weakref.ReferenceType[_Box]] = []

    def _make_cycle_model() -> None:
        box = _Box()
        box_ref.append(weakref.ref(box))

        class WrapCycle(Model):
            x: int

            @field_validator("x", mode="wrap")
            @classmethod
            def _keep_handler(cls, v: Any, handler: Any) -> Any:
                box.handler = handler  # type: ignore[attr-defined]
                # Calling handler twice verifies non-consuming lock release.
                assert handler(v) == handler(v)
                return handler(v)

        inst = WrapCycle.model_validate({"x": 42})
        assert inst.x == 42

    _make_cycle_model()
    gc.collect()
    assert box_ref[0]() is None

    # Direct dict[str, ModelWithHook] under duplicate_keys="last" skips hooks on shadowed keys.
    seen_direct: list[int] = []

    class ScoredDirect(Model):
        model_config = {"duplicate_keys": "last"}
        v: int

        @field_validator("v")
        @classmethod
        def _track(cls, v: int) -> int:
            seen_direct.append(v)
            return v

    class DirectBagLast(Model):
        model_config = {"duplicate_keys": "last"}
        items: dict[str, ScoredDirect]

    bag = DirectBagLast.model_validate_json(b'{"items": {"a": {"v": 1}, "a": {"v": 2}}}')
    assert bag.items["a"].v == 2
    assert seen_direct == [2]


def test_deferred_hooks_duplicates_and_chained_wrap_gc() -> None:
    import gc
    import weakref

    from stury import AliasChoices, Field

    # 1. Frame::Struct nested hooks under duplicate_keys="last" and AliasChoices (duplicate_keys="first").
    seen_struct_last: list[int] = []

    class InnerLast(Model):
        v: int

        @field_validator("v")
        @classmethod
        def _track(cls, v: int) -> int:
            seen_struct_last.append(v)
            return v

    class OuterLast(Model):
        model_config = {"duplicate_keys": "last"}
        item: InnerLast
        items: list[InnerLast] = Field(default_factory=list)

    out_last = OuterLast.model_validate_json(
        b'{"item": {"v": 1}, "item": {"v": 2}, "items": [{"v": 10}], "items": [{"v": 20}, {"v": 30}]}'
    )
    assert out_last.item.v == 2
    assert [it.v for it in out_last.items] == [20, 30]
    assert seen_struct_last == [2, 20, 30]

    # Invalid shadowed value under duplicate_keys="last" emits neither hook calls nor errors.
    seen_struct_shadow_err: list[int] = []

    class InnerShadowErr(Model):
        v: int

        @field_validator("v")
        @classmethod
        def _track(cls, v: int) -> int:
            seen_struct_shadow_err.append(v)
            return v

    class OuterShadowErr(Model):
        model_config = {"duplicate_keys": "last"}
        item: InnerShadowErr

    out_se = OuterShadowErr.model_validate_json(
        b'{"item": {"v": "bad"}, "item": 99, "item": {"v": 7}}'
    )
    assert out_se.item.v == 7
    assert seen_struct_shadow_err == [7]

    # AliasChoices under duplicate_keys="first": lower-priority key appearing first must not fire hooks
    # when a higher-priority alias arrives later in the same object.
    seen_alias: list[int] = []

    class InnerAlias(Model):
        v: int

        @field_validator("v")
        @classmethod
        def _track(cls, v: int) -> int:
            seen_alias.append(v)
            return v

    class OuterAlias(Model):
        model_config = {"duplicate_keys": "first"}
        item: InnerAlias = Field(validation_alias=AliasChoices("primary", "fallback"))
        items: list[InnerAlias] = Field(
            default_factory=list,
            validation_alias=AliasChoices("primary_list", "fallback_list"),
        )

    out_alias = OuterAlias.model_validate_json(
        b'{"fallback": {"v": 1}, "primary": {"v": 2}, '
        b'"fallback_list": [{"v": 10}], "primary_list": [{"v": 20}]}'
    )
    assert out_alias.item.v == 2
    assert [it.v for it in out_alias.items] == [20]
    assert seen_alias == [2, 20]

    # Higher-priority alias appearing first skips later lower-priority alias.
    seen_alias.clear()
    out_alias_rev = OuterAlias.model_validate_json(
        b'{"primary": {"v": 3}, "fallback": {"v": 4}, '
        b'"primary_list": [{"v": 30}], "fallback_list": [{"v": 40}]}'
    )
    assert out_alias_rev.item.v == 3
    assert [it.v for it in out_alias_rev.items] == [30]
    assert seen_alias == [3, 30]

    # 2. Frame::Dict defer_last edge cases: scalar->container, container->scalar, invalid->valid, cyclic model.
    seen_dict_edge: list[int] = []

    class HookedVal(Model):
        v: int

        @field_validator("v")
        @classmethod
        def _track(cls, v: int) -> int:
            seen_dict_edge.append(v)
            return v

    class DictEdge(Model):
        model_config = {"duplicate_keys": "last"}
        m: dict[str, HookedVal]

    # Scalar-then-container overwrite + invalid container-then-valid container overwrite.
    de1 = DictEdge.model_validate_json(
        b'{"m": {"a": 123, "a": {"v": 1}, "b": {"v": "bad"}, "b": {"v": 2}}}'
    )
    assert de1.m["a"].v == 1 and de1.m["b"].v == 2
    assert seen_dict_edge == [1, 2]

    # Container-then-scalar overwrite (winning scalar wins and fails validation; shadowed container emits no hook).
    seen_dict_edge.clear()
    with pytest.raises(SturyValidationError):
        DictEdge.model_validate_json(b'{"m": {"a": {"v": 99}, "a": 123}}')
    assert seen_dict_edge == []

    # Container-then-scalar where scalar IS valid for Union[HookedVal, int].
    class DictUnionEdge(Model):
        model_config = {"duplicate_keys": "last"}
        m: dict[str, Union[HookedVal, int]]

    de2 = DictUnionEdge.model_validate_json(b'{"m": {"a": {"v": 5}, "a": 42, "b": 7, "b": {"v": 8}}}')
    assert de2.m["a"] == 42 and isinstance(de2.m["b"], HookedVal) and de2.m["b"].v == 8
    assert seen_dict_edge == [8]

    # Cyclic self-referential model under dict[str, Node].
    seen_cyc: list[int] = []

    class TreeNode(Model):
        model_config = {"duplicate_keys": "last"}
        v: int
        children: dict[str, TreeNode] = Field(default_factory=dict)

        @field_validator("v")
        @classmethod
        def _track(cls, v: int) -> int:
            seen_cyc.append(v)
            return v

    root = TreeNode.model_validate_json(
        b'{"v": 1, "children": {"c": {"v": 2}, "c": {"v": 3, "children": {"g": {"v": 4}, "g": {"v": 5}}}}}'
    )
    assert root.v == 1
    assert root.children["c"].v == 3
    assert root.children["c"].children["g"].v == 5
    assert seen_cyc == [1, 3, 5]

    # 3. Chained (>= 2) wrap validators forming a cycle through WrapStep::Hook::next are collected by GC.
    class _WrapBox:
        pass

    box_refs: list[weakref.ReferenceType[_WrapBox]] = []

    def _make_chained_wrap_cycle() -> None:
        b1 = _WrapBox()
        b2 = _WrapBox()
        box_refs.append(weakref.ref(b1))
        box_refs.append(weakref.ref(b2))

        class ChainedWrap(Model):
            x: int

            @field_validator("x", mode="wrap")
            @classmethod
            def _outer(cls, v: Any, handler: Any) -> Any:
                b1.handler = handler  # type: ignore[attr-defined]
                return handler(v) + 1

            @field_validator("x", mode="wrap")
            @classmethod
            def _inner(cls, v: Any, handler: Any) -> Any:
                b2.handler = handler  # type: ignore[attr-defined]
                return handler(v) * 2

        inst = ChainedWrap.model_validate({"x": 5})
        assert inst.x == 11

    _make_chained_wrap_cycle()
    gc.collect()
    assert box_refs[0]() is None
    assert box_refs[1]() is None


def test_dataclass_factory_alias_and_hook_reachability() -> None:
    # 1. dataclass __post_init__ and default_factory deferral under duplicate_keys="last"
    #    (both Frame::Struct and dict[str, ...]) and AliasChoices.
    post_init_log: list[int] = []
    factory_log: list[str] = []

    @dataclasses.dataclass
    class HookedDC:
        v: int

        def __post_init__(self) -> None:
            post_init_log.append(self.v)

    class FactoryInner(Model):
        v: int
        tag: str = Field(
            default_factory=lambda: (factory_log.append("made") or f"t{len(factory_log)}")
        )

    class StructLastDefer(Model):
        model_config = {"duplicate_keys": "last"}
        dc: HookedDC
        fi: FactoryInner

    sl = StructLastDefer.model_validate_json(
        b'{"dc": {"v": 1}, "dc": {"v": 2}, "fi": {"v": 10}, "fi": {"v": 20}}'
    )
    assert sl.dc.v == 2 and sl.fi.v == 20 and sl.fi.tag == "t1"
    assert post_init_log == [2]
    assert factory_log == ["made"]

    post_init_log.clear()
    factory_log.clear()

    class DictLastDefer(Model):
        model_config = {"duplicate_keys": "last"}
        dcs: dict[str, HookedDC]
        fis: dict[str, FactoryInner]

    dl = DictLastDefer.model_validate_json(
        b'{"dcs": {"k": {"v": 3}, "k": {"v": 4}}, "fis": {"k": {"v": 30}, "k": {"v": 40}}}'
    )
    assert dl.dcs["k"].v == 4 and dl.fis["k"].v == 40 and dl.fis["k"].tag == "t1"
    assert post_init_log == [4]
    assert factory_log == ["made"]

    post_init_log.clear()
    factory_log.clear()

    class AliasDefer(Model):
        model_config = {"duplicate_keys": "first"}
        dc: HookedDC = Field(validation_alias=AliasChoices("dc_hi", "dc_lo"))
        fi: FactoryInner = Field(validation_alias=AliasChoices("fi_hi", "fi_lo"))

    ad = AliasDefer.model_validate_json(
        b'{"dc_lo": {"v": 5}, "dc_hi": {"v": 6}, "fi_lo": {"v": 50}, "fi_hi": {"v": 60}}'
    )
    assert ad.dc.v == 6 and ad.fi.v == 60 and ad.fi.tag == "t1"
    assert post_init_log == [6]
    assert factory_log == ["made"]

    # 2. AliasChoices under duplicate_keys="refuse" rejects duplicate keys, and populate_by_name=True
    #    under duplicate_keys="first" defers lower-priority name when higher-priority alias follows.
    class AliasRefuse(Model):
        model_config = {"duplicate_keys": "refuse"}
        x: int = Field(validation_alias=AliasChoices("primary", "fallback"))

    assert AliasRefuse.model_validate_json(b'{"primary": 1}').x == 1
    assert AliasRefuse.model_validate_json(b'{"fallback": 2}').x == 2
    with pytest.raises(SturyValidationError) as exc_refuse:
        AliasRefuse.model_validate_json(b'{"primary": 1, "primary": 2}')
    assert exc_refuse.value.errors()[0]["type"] == "duplicate_key"
    with pytest.raises(SturyValidationError) as exc_refuse_fb:
        AliasRefuse.model_validate_json(b'{"primary": 1, "fallback": 2, "fallback": 3}')
    assert exc_refuse_fb.value.errors()[0]["type"] == "duplicate_key"

    pop_log: list[int] = []

    class InnerPop(Model):
        v: int

        @field_validator("v")
        @classmethod
        def _track(cls, v: int) -> int:
            pop_log.append(v)
            return v

    class PopByNameFirst(Model):
        model_config = {"duplicate_keys": "first", "populate_by_name": True}
        item: InnerPop = Field(validation_alias="aliased_item")

    pop_res = PopByNameFirst.model_validate_json(
        b'{"item": {"v": 1}, "aliased_item": {"v": 2}}'
    )
    assert pop_res.item.v == 2
    assert pop_log == [2]

    # 3. model_validator(mode="after") and DiscriminatedUnion / tuple reachability.
    mv_log: list[int] = []

    class AfterValidated(Model):
        v: int

        @model_validator(mode="after")
        def _record(self) -> AfterValidated:
            mv_log.append(self.v)
            return self

    class KindA(Model):
        kind: Literal["a"]
        item: AfterValidated

    class KindB(Model):
        kind: Literal["b"]
        val: int

    class ReachContainer(Model):
        model_config = {"duplicate_keys": "last"}
        choice: Annotated[Union[KindA, KindB], Field(discriminator="kind")]
        pair: tuple[AfterValidated, int]

    rc = ReachContainer.model_validate_json(
        b'{"choice": {"kind": "a", "item": {"v": 1}}, '
        b'"choice": {"kind": "a", "item": {"v": 2}}, '
        b'"pair": [{"v": 10}, 99], '
        b'"pair": [{"v": 20}, 100]}'
    )
    assert isinstance(rc.choice, KindA) and rc.choice.item.v == 2
    assert rc.pair[0].v == 20 and rc.pair[1] == 100
    assert mv_log == [2, 20]


def test_dtd_autodetect_dict_errs_dup_override_dump_gc_and_missing_factory() -> None:
    import weakref

    # 1. compile_schema(src) (format=None) auto-detecting XmlDtd (<!ELEMENT / <!DOCTYPE) after prolog/comments.
    dtd_elem = (
        b'\xef\xbb\xbf<?xml version="1.0"?><!-- lead -->\n'
        b"<!ELEMENT root (item+)><!ELEMENT item (#PCDATA)>"
    )
    dtd_schema = stury.compile_schema(dtd_elem)
    assert dtd_schema.check(b"<root><item>ok</item></root>", format="xml")

    dtd_doctype = b"<!-- c -->\n<!DOCTYPE root [<!ELEMENT root (#PCDATA)>]>"
    assert stury.compile_schema(dtd_doctype) is not None

    # 2. Frame::Dict entry with BOTH invalid key and invalid value reports errors for both.
    class HookedVal(Model):
        v: int

        @field_validator("v")
        @classmethod
        def _check(cls, v: int) -> int:
            return v

    ta_dict = TypeAdapter(dict[int, HookedVal])
    with pytest.raises(SturyValidationError) as exc_dict:
        ta_dict.validate_json(b'{"bad_key": {"v": "bad"}}')
    dict_errs = exc_dict.value.errors()
    assert len(dict_errs) == 2
    err_locs = [tuple(e["loc"]) for e in dict_errs]
    assert ("bad_key",) in err_locs
    assert ("bad_key", "v") in err_locs

    # 3. options={"duplicates": "last"} overriding model_config={"duplicate_keys": "first"} on the DemandSink JSON path
    #    with hooked nested models and factories, plus root-level TypeAdapter(dict[str, HookedModel]).
    hook_calls: list[int] = []
    factory_calls: list[int] = []

    class HookedWithFactory(Model):
        v: int
        tag: str = Field(
            default_factory=lambda: (factory_calls.append(1) or f"t{len(factory_calls)}")
        )

        @field_validator("v")
        @classmethod
        def _track(cls, v: int) -> int:
            hook_calls.append(v)
            return v

    class FirstConfigured(Model):
        model_config = {"duplicate_keys": "first"}
        item: HookedWithFactory
        items: dict[str, HookedWithFactory]

    res = FirstConfigured.model_validate_bytes(
        b'{"item": {"v": 1}, "item": {"v": 2}, "items": {"a": {"v": 10}, "a": {"v": 20}}}',
        "json",
        options={"duplicates": "last"},
    )
    assert res.item.v == 2
    assert res.items["a"].v == 20
    assert hook_calls == [2, 20]
    assert len(factory_calls) == 2

    hook_calls.clear()
    factory_calls.clear()
    ta_root_dict = TypeAdapter(dict[str, HookedWithFactory])
    root_res = ta_root_dict.validate_bytes(
        b'{"k": {"v": 5}, "k": {"v": 6}}',
        "json",
        options={"duplicates": "last"},
    )
    assert root_res["k"].v == 6
    assert hook_calls == [6]
    assert len(factory_calls) == 1

    # 4. _DefaultDumpHandler cyclic-GC test when @model_serializer(mode="wrap") retains handler on self.
    inst_refs: list[weakref.ReferenceType[Any]] = []

    def _make_dump_cycle() -> None:
        class DumpCycle(Model):
            x: int

            @model_serializer(mode="wrap")
            def _wrap_dump(self, handler: Any) -> Any:
                object.__setattr__(self, "_saved_handler", handler)
                return handler()

        inst = DumpCycle.model_validate({"x": 7})
        inst_refs.append(weakref.ref(inst))
        assert inst.model_dump() == {"x": 7}

    _make_dump_cycle()
    gc.collect()
    assert inst_refs[0]() is None

    # 5. fill_struct_defaults does NOT run default_factory when a required field is missing
    #    (both invalid ModelA.model_validate_json and SmartUnion ModelA | ModelB).
    fact_runs: list[str] = []

    class ModelA(Model):
        req_a: int
        extra_a: list[int] = Field(default_factory=lambda: (fact_runs.append("a") or [1]))

    class ModelB(Model):
        req_b: str
        extra_b: list[str] = Field(default_factory=lambda: (fact_runs.append("b") or ["ok"]))

    with pytest.raises(SturyValidationError) as exc_miss:
        ModelA.model_validate_json(b"{}")
    assert exc_miss.value.errors()[0]["type"] == "missing"
    assert fact_runs == []

    ta_union = TypeAdapter(Union[ModelA, ModelB])
    u_res = ta_union.validate_json(b'{"req_b": "hello"}')
    assert isinstance(u_res, ModelB) and u_res.req_b == "hello" and u_res.extra_b == ["ok"]
    assert fact_runs == ["b"]


def test_dict_key_and_value_errors_unified() -> None:
    class PlainModel(Model):
        v: int

    class HookedVal(Model):
        v: int

        @field_validator("v")
        @classmethod
        def _check(cls, v: int) -> int:
            return v

    # PlainModel (no hooks) -> Frame::Dict receives Frame::Struct errors via deliver_value
    with pytest.raises(SturyValidationError) as exc_plain:
        TypeAdapter(dict[int, PlainModel]).validate_json(b'{"bad_key": {"v": "bad"}}')
    plain_errs = exc_plain.value.errors()
    assert len(plain_errs) == 2
    plain_locs = [tuple(e["loc"]) for e in plain_errs]
    assert ("bad_key",) in plain_locs
    assert ("bad_key", "v") in plain_locs

    # Wrong container value type -> Frame::Dict validates key alongside expected node error code
    with pytest.raises(SturyValidationError) as exc_arr:
        TypeAdapter(dict[int, int]).validate_json(b'{"bad_key": [1, 2]}')
    arr_errs = exc_arr.value.errors()
    assert len(arr_errs) == 2
    assert all(tuple(e["loc"]) == ("bad_key",) for e in arr_errs)
    assert [e["type"] for e in arr_errs] == ["int_type", "int_type"]

    with pytest.raises(SturyValidationError) as exc_arr_str:
        TypeAdapter(dict[int, str]).validate_json(b'{"bad_key": [1, 2]}')
    arr_str_errs = exc_arr_str.value.errors()
    assert len(arr_str_errs) == 2
    assert all(tuple(e["loc"]) == ("bad_key",) for e in arr_str_errs)
    assert {e["type"] for e in arr_str_errs} == {"int_type", "string_type"}

    # HookedVal under duplicates="first" (non-deferred Frame::Dict -> Frame::Struct)
    with pytest.raises(SturyValidationError) as exc_hooked:
        TypeAdapter(dict[int, HookedVal]).validate_bytes(
            b'{"bad_key": {"v": "bad"}}',
            "json",
            options={"duplicates": "first"},
        )
    hooked_errs = exc_hooked.value.errors()
    assert len(hooked_errs) == 2
    hooked_locs = [tuple(e["loc"]) for e in hooked_errs]
    assert ("bad_key",) in hooked_locs
    assert ("bad_key", "v") in hooked_locs


def test_sibling_error_preserves_nested_struct_defaults_and_validators() -> None:
    events: list[str] = []
    outer_factory_calls: list[int] = []

    class Inner(Model):
        x: int
        tag: str = "def"
        items: list[int] = Field(default_factory=lambda: [1, 2])

        @model_validator(mode="after")
        def _after_inner(self) -> Inner:
            assert self.tag == "def"
            assert self.items == [1, 2]
            events.append(f"inner_after:{self.x}:{self.tag}")
            if self.x == 0:
                raise ValueError("inner x cannot be zero")
            return self

    class Outer(Model):
        bad: int
        inner: Inner
        outer_extra: list[int] = Field(
            default_factory=lambda: (outer_factory_calls.append(1) or [99])
        )

        @field_validator("inner", mode="after")
        @classmethod
        def _after_outer_inner(cls, v: Inner) -> Inner:
            assert isinstance(v, Inner)
            assert v.tag == "def"
            assert v.items == [1, 2]
            events.append(f"outer_field_after:{v.x}:{v.tag}")
            if v.x == 2:
                raise ValueError("outer rejected inner")
            return v

    def _run_all(x_val: int) -> list[list[dict[str, Any]]]:
        all_errs: list[list[dict[str, Any]]] = []
        calls = [
            lambda: Outer.model_validate({"bad": "nope", "inner": {"x": x_val}}),
            lambda: Outer.model_validate_json(
                f'{{"bad": "nope", "inner": {{"x": {x_val}}}}}'.encode()
            ),
            lambda: Outer.model_validate_bytes(
                f"bad: nope\ninner:\n  x: {x_val}\n".encode(),
                "yaml",
            ),
        ]
        for fn in calls:
            events.clear()
            outer_factory_calls.clear()
            with pytest.raises(SturyValidationError) as exc:
                fn()
            errs = exc.value.errors()
            assert outer_factory_calls == []
            if x_val == 1:
                assert events == ["inner_after:1:def", "outer_field_after:1:def"]
            elif x_val == 0:
                assert events == ["inner_after:0:def"]
            elif x_val == 2:
                assert events == ["inner_after:2:def", "outer_field_after:2:def"]
            all_errs.append(errs)
        return all_errs

    # Valid Inner with defaults + after validators runs even when sibling `bad` fails.
    for errs in _run_all(1):
        assert [tuple(e["loc"]) for e in errs] == [("bad",)]

    # Inner @model_validator(mode="after") error is still reported alongside `bad`.
    for errs in _run_all(0):
        locs = [tuple(e["loc"]) for e in errs]
        assert ("bad",) in locs
        assert ("inner",) in locs

    # Outer @field_validator("inner", mode="after") error is also reported alongside `bad`.
    for errs in _run_all(2):
        locs = [tuple(e["loc"]) for e in errs]
        assert ("bad",) in locs
        assert ("inner",) in locs


def test_parse_bool_str_lax_coercion() -> None:
    ta = TypeAdapter(bool)
    truthy = ("true", "TRUE", "yes", "on", "t", "y", "1")
    falsy = ("false", "FALSE", "no", "off", "f", "n", "0")
    rejected = ("truee", " true")

    for s in truthy:
        assert ta.validate_python(s) is True
        assert ta.validate_json(f'"{s}"'.encode()) is True

    for s in falsy:
        assert ta.validate_python(s) is False
        assert ta.validate_json(f'"{s}"'.encode()) is False

    for s in rejected:
        with pytest.raises(SturyValidationError):
            ta.validate_python(s)
        with pytest.raises(SturyValidationError):
            ta.validate_json(f'"{s}"'.encode())


def test_alias_path_duplicate_prefix_keys() -> None:
    class MetaLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        x: int = Field(validation_alias=AliasPath("meta", "x"))
        y: int = Field(default=0, validation_alias=AliasPath("meta", "y"))

    class MetaFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        x: int = Field(validation_alias=AliasPath("meta", "x"))
        y: int = Field(default=0, validation_alias=AliasPath("meta", "y"))

    # DemandSink JSON path: duplicate_keys="last" takes winning prefix subtree only.
    m_last = MetaLast.model_validate_json(b'{"meta": {"x": 1, "y": 99}, "meta": {"x": 2}}')
    assert m_last.x == 2 and m_last.y == 0

    with pytest.raises(SturyValidationError) as exc_last_miss:
        MetaLast.model_validate_json(b'{"meta": {"x": 1}, "meta": {}}')
    errs = exc_last_miss.value.errors()
    assert len(errs) == 1 and tuple(errs[0]["loc"]) == ("x",) and errs[0]["type"] == "missing"

    # DemandSink JSON path: duplicate_keys="first" ignores subsequent prefix subtrees.
    with pytest.raises(SturyValidationError) as exc_first_miss:
        MetaFirst.model_validate_json(b'{"meta": {}, "meta": {"x": 2}}')
    errs = exc_first_miss.value.errors()
    assert len(errs) == 1 and tuple(errs[0]["loc"]) == ("x",) and errs[0]["type"] == "missing"

    m_first = MetaFirst.model_validate_json(b'{"meta": {"x": 1}, "meta": {"x": 2, "y": 99}}')
    assert m_first.x == 1 and m_first.y == 0

    # TreeTape/CapturedVal path (YAML -> CapturedVal): identical semantics for both "last" and "first".
    yaml_last_win = b"meta:\n  x: 1\n  y: 99\nmeta:\n  x: 2\n"
    m_yaml_last = MetaLast.model_validate_bytes(yaml_last_win, "yaml")
    assert m_yaml_last.x == 2 and m_yaml_last.y == 0

    yaml_last_empty = b"meta:\n  x: 1\nmeta: {}\n"
    with pytest.raises(SturyValidationError) as exc_yaml_last:
        MetaLast.model_validate_bytes(yaml_last_empty, "yaml")
    errs = exc_yaml_last.value.errors()
    assert len(errs) == 1 and tuple(errs[0]["loc"]) == ("x",) and errs[0]["type"] == "missing"

    yaml_first_empty = b"meta: {}\nmeta:\n  x: 2\n"
    with pytest.raises(SturyValidationError) as exc_yaml_first:
        MetaFirst.model_validate_bytes(yaml_first_empty, "yaml")
    errs = exc_yaml_first.value.errors()
    assert len(errs) == 1 and tuple(errs[0]["loc"]) == ("x",) and errs[0]["type"] == "missing"

    yaml_first_win = b"meta:\n  x: 1\nmeta:\n  x: 2\n  y: 99\n"
    m_yaml_first = MetaFirst.model_validate_bytes(yaml_first_win, "yaml")
    assert m_yaml_first.x == 1 and m_yaml_first.y == 0

    # TreeTape/CapturedVal path (CapturedVal via Union on JSON + Python dict): verify consistent extraction.
    ta_last = TypeAdapter(Union[MetaLast, int])
    u_last = ta_last.validate_json(b'{"meta": {"x": 1, "y": 99}, "meta": {"x": 2}}')
    assert isinstance(u_last, MetaLast) and u_last.x == 2 and u_last.y == 0
    with pytest.raises(SturyValidationError):
        ta_last.validate_json(b'{"meta": {"x": 1}, "meta": {}}')

    ta_first = TypeAdapter(Union[MetaFirst, int])
    with pytest.raises(SturyValidationError):
        ta_first.validate_json(b'{"meta": {}, "meta": {"x": 2}}')

    d_last = MetaLast.model_validate({"meta": {"x": 2}})
    assert d_last.x == 2 and d_last.y == 0
    with pytest.raises(SturyValidationError) as exc_dict_miss:
        MetaLast.model_validate({"meta": {}})
    assert exc_dict_miss.value.errors()[0]["type"] == "missing"

    d_first = MetaFirst.model_validate({"meta": {"x": 1}})
    assert d_first.x == 1 and d_first.y == 0
    with pytest.raises(SturyValidationError) as exc_dict_first_miss:
        MetaFirst.model_validate({"meta": {}})
    assert exc_dict_first_miss.value.errors()[0]["type"] == "missing"

    # Key acting as BOTH direct field and AliasPath prefix under "last" and "first".
    class DirectAndAliasLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        meta: dict[str, int]
        x: int = Field(validation_alias=AliasPath("meta", "x"))
        y: int = Field(default=0, validation_alias=AliasPath("meta", "y"))

    da_last = DirectAndAliasLast.model_validate_json(
        b'{"meta": {"x": 1, "y": 99}, "meta": {"x": 2}}'
    )
    assert da_last.meta == {"x": 2} and da_last.x == 2 and da_last.y == 0

    class DirectAndAliasFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        meta: dict[str, int]
        x: int = Field(validation_alias=AliasPath("meta", "x"))
        y: int = Field(default=0, validation_alias=AliasPath("meta", "y"))

    with pytest.raises(SturyValidationError) as exc_da_first:
        DirectAndAliasFirst.model_validate_json(b'{"meta": {}, "meta": {"x": 2}}')
    assert exc_da_first.value.errors()[0]["type"] == "missing"


def test_deep_capture_depth_limit_and_drop() -> None:
    ta_any = TypeAdapter(Any)
    with pytest.raises(stury.SturyLimitError):
        ta_any.validate_json(b"[" * 10_000 + b"]" * 10_000)

    with pytest.raises(stury.SturyLimitError):
        ta_any.validate_json(b'{"a":' * 10_000 + b"1" + b"}" * 10_000)

    # TreeTape/CapturedVal path builds the full 10k-deep CapturedVal via tape_to_captured, rejects at depth limit,
    # and drops the 10k-deep CapturedVal iteratively without stack overflow.
    with pytest.raises(stury.SturyLimitError):
        ta_any.validate_bytes(b"[" * 10_000 + b"]" * 10_000, "json5")


def test_arrow_zero_batch_stream_error_and_named_tz() -> None:
    try:
        import pyarrow as pa
    except ImportError:
        pytest.skip("pyarrow not installed")

    bad_variant_schema = pa.schema(
        [
            pa.field(
                "v",
                pa.struct([pa.field("metadata", pa.string()), pa.field("value", pa.binary())]),
                metadata={b"ARROW:extension:name": b"arrow.parquet.variant"},
            )
        ]
    )
    bad_reader = pa.RecordBatchReader.from_batches(bad_variant_schema, [])
    with pytest.raises(stury.SturyError, match="must be binary"):
        stury.from_arrow(bad_reader)

    tz_schema = pa.schema(
        [
            pa.field("ts", pa.timestamp("us", tz="America/New_York")),
            pa.field("ts_off", pa.timestamp("us", tz="+02:00")),
        ]
    )
    tz_reader = pa.RecordBatchReader.from_batches(tz_schema, [])
    tbl = stury.from_arrow(tz_reader)
    pa_out = pa.table(tbl)
    assert pa_out.num_rows == 0
    assert pa_out.schema.field("ts").type == pa.timestamp("us", tz="America/New_York")
    assert pa_out.schema.field("ts_off").type == pa.timestamp("us", tz="+02:00")


def test_wrong_container_deliver_value_and_escaped_struct_keys() -> None:
    class LastScalar(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        x: int

    # Wrong container under duplicate_keys="last" overwritten by valid scalar succeeds.
    assert LastScalar.model_validate_json(b'{"x": [1, 2], "x": 42}').x == 42
    assert LastScalar.model_validate_json(b'{"x": {"k": 1}, "x": 42}').x == 42

    # Without overwrite, reports int_type at ("x",) rather than missing.
    with pytest.raises(SturyValidationError) as exc_wc:
        LastScalar.model_validate_json(b'{"x": [1, 2]}')
    wc_errs = exc_wc.value.errors()
    assert len(wc_errs) == 1
    assert tuple(wc_errs[0]["loc"]) == ("x",)
    assert wc_errs[0]["type"] == "int_type"

    # Inside Frame::List: nested array where int expected reports int_type at index 0 only.
    with pytest.raises(SturyValidationError) as exc_list:
        TypeAdapter(list[int]).validate_json(b"[[1, 2], 3]")
    list_errs = exc_list.value.errors()
    assert len(list_errs) == 1
    assert tuple(list_errs[0]["loc"]) == (0,)
    assert list_errs[0]["type"] == "int_type"

    # Escaped JSON keys exercising handle_struct_key's zero-alloc key_scratch borrow.
    class KnownKey(Model):
        a: int

    assert KnownKey.model_validate_json(b'{"\\u0061": 1}').a == 1

    class RefuseKey(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        a: int

    with pytest.raises(SturyValidationError) as exc_ref_known:
        RefuseKey.model_validate_json(b'{"a": 1, "\\u0061": 2}')
    ref_errs = exc_ref_known.value.errors()
    assert len(ref_errs) == 1
    assert tuple(ref_errs[0]["loc"]) == ("a",)
    assert ref_errs[0]["type"] == "duplicate_key"

    with pytest.raises(SturyValidationError) as exc_ref_unk:
        RefuseKey.model_validate_json(b'{"a": 1, "\\u007a": 2, "z": 3}')
    unk_errs = exc_ref_unk.value.errors()
    assert len(unk_errs) == 1
    assert tuple(unk_errs[0]["loc"]) == ("z",)
    assert unk_errs[0]["type"] == "duplicate_key"

    class ForbidKey(Model):
        model_config: ConfigDict = {"extra": "forbid"}
        a: int

    with pytest.raises(SturyValidationError) as exc_forbid:
        ForbidKey.model_validate_json(b'{"a": 1, "\\u0062": 2}')
    forbid_errs = exc_forbid.value.errors()
    assert len(forbid_errs) == 1
    assert tuple(forbid_errs[0]["loc"]) == ("b",)
    assert forbid_errs[0]["type"] == "extra_forbidden"

    class AllowKey(Model):
        model_config: ConfigDict = {"extra": "allow"}
        a: int

    allowed = AllowKey.model_validate_json(b'{"\\u0061": 1, "\\u0062": 2}')
    assert allowed.a == 1
    assert allowed.model_dump() == {"a": 1, "b": 2}

    class AllowFirstKey(Model):
        model_config: ConfigDict = {"extra": "allow", "duplicate_keys": "first"}
        a: int

    allowed_first = AllowFirstKey.model_validate_json(b'{"\\u0061": 1, "\\u0062": 2, "b": 99}')
    assert allowed_first.a == 1
    assert allowed_first.model_dump() == {"a": 1, "b": 2}


def test_dict_min_length_uses_seen_entry_count() -> None:
    class DictMinLen(Model):
        m: dict[str, int] = Field(min_length=2)

    # Invalid value in a 2-entry dict must NOT emit a spurious `too_short`.
    for fn in (
        lambda: DictMinLen.model_validate_json(b'{"m": {"a": "bad", "b": 2}}'),
        lambda: DictMinLen.model_validate_bytes(b"m:\n  a: bad\n  b: 2\n", "yaml"),
        lambda: DictMinLen.model_validate({"m": {"a": "bad", "b": 2}}),
    ):
        with pytest.raises(SturyValidationError) as exc:
            fn()
        errs = exc.value.errors()
        assert len(errs) == 1
        assert tuple(errs[0]["loc"]) == ("m", "a")
        assert errs[0]["type"] != "too_short"

    # Genuine 1-entry dict still emits `too_short`.
    for fn in (
        lambda: DictMinLen.model_validate_json(b'{"m": {"a": 1}}'),
        lambda: DictMinLen.model_validate_bytes(b"m:\n  a: 1\n", "yaml"),
        lambda: DictMinLen.model_validate({"m": {"a": 1}}),
    ):
        with pytest.raises(SturyValidationError) as exc_short:
            fn()
        errs = exc_short.value.errors()
        assert len(errs) == 1
        assert tuple(errs[0]["loc"]) == ("m",)
        assert errs[0]["type"] == "too_short"


def test_deep_struct_alias_depth_parity_yaml_merge_and_coerced_dict_len() -> None:
    # 1. 10,000-deep nesting inside a Model struct field and AliasPath via JSON array & json5
    #    must never stack-overflow (zero recursive clone in validate_struct_body; iterative Clone/Drop).
    class DeepField(Model):
        payload: Any

    class DeepAlias(Model):
        x: Any = Field(validation_alias=AliasPath("wrap", "inner"))

    class DeepAliasSibling(Model):
        x: int = Field(validation_alias=AliasPath("wrap", "x"))

    # 9,990 brackets + wrapper containers stay within JSON/JSON5's 10,000 parser depth limit so
    # the full ~10k-deep CapturedVal reaches `validate_struct_body` without stack overflow in
    # `CapturedVal::clone()`.
    deep_arr = b"[" * 9_990 + b"]" * 9_990
    deep_field_obj = b'{"payload":' + deep_arr + b"}"
    deep_alias_obj = b'{"wrap":{"inner":' + deep_arr + b"}}"
    deep_sibling_obj = b'{"wrap":{"deep":' + deep_arr + b',"x":42}}'

    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        DeepField.model_validate_many(b"[" + deep_field_obj + b"]", format="json")
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        DeepField.model_validate_bytes(deep_field_obj, format="json5")

    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        DeepAlias.model_validate_many(b"[" + deep_alias_obj + b"]", format="json")
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        DeepAlias.model_validate_bytes(deep_alias_obj, format="json5")

    # Unused ~10k-deep sibling under an AliasPath prefix succeeds cleanly with zero deep-clone.
    sib_many = DeepAliasSibling.model_validate_many(b"[" + deep_sibling_obj + b"]", format="json")
    assert len(sib_many) == 1 and sib_many[0].x == 42
    sib_j5 = DeepAliasSibling.model_validate_bytes(deep_sibling_obj, format="json5")
    assert sib_j5.x == 42

    # 2. Recursive Models without Union/Any hit MAX_MODEL_DEPTH with exact parity across
    #    model_validate (Python dict), model_validate_json (DemandSink JSON path), and TreeTape/CapturedVal path (JSON5 / JSON array),
    #    while YAML stays bounded by its parser's 128-level depth limit.
    # 2a. Zero-hook recursive model (no default_factory, no Union, no Any) exercises pure DemandSink JSON path
    #     Frame::Struct + Frame::List without entering Frame::Capture.
    class PureChainNoDef(Model):
        children: list[PureChainNoDef]

    PureChainNoDef.model_rebuild(_types_namespace={"PureChainNoDef": PureChainNoDef})

    def _make_nodef_py(depth: int) -> dict[str, Any]:
        cur: dict[str, Any] = {"children": []}
        for _ in range(depth):
            cur = {"children": [cur]}
        return cur

    def _make_nodef_json(depth: int) -> bytes:
        return b'{"children":[' * depth + b'{"children":[]}' + b"]}" * depth

    # Depth 255 -> 512 containers (innermost `[]` at depth 511 <= 512): succeeds everywhere.
    assert PureChainNoDef.model_validate(_make_nodef_py(255)) is not None
    assert PureChainNoDef.model_validate_json(_make_nodef_json(255)) is not None
    assert PureChainNoDef.model_validate_bytes(_make_nodef_json(255), "json5") is not None
    assert (
        len(PureChainNoDef.model_validate_many(b"[" + _make_nodef_json(255) + b"]", "json")) == 1
    )

    # Depth 256 -> 514 containers (innermost `[]` at depth 513 > 512): SturyLimitError everywhere.
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        PureChainNoDef.model_validate(_make_nodef_py(256))
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        PureChainNoDef.model_validate_json(_make_nodef_json(256))
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        PureChainNoDef.model_validate_bytes(_make_nodef_json(256), "json5")
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        PureChainNoDef.model_validate_many(b"[" + _make_nodef_json(256) + b"]", "json")
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        PureChainNoDef.model_validate_json(_make_nodef_json(600))

    # 2b. Recursive model with default_factory=list (empty `{}` leaf at container #513).
    class PureChain(Model):
        children: list[PureChain] = Field(default_factory=list)

    PureChain.model_rebuild(_types_namespace={"PureChain": PureChain})

    def _make_chain_py(depth: int) -> dict[str, Any]:
        cur: dict[str, Any] = {}
        for _ in range(depth):
            cur = {"children": [cur]}
        return cur

    def _make_chain_json(depth: int) -> bytes:
        return b'{"children":[' * depth + b"{}" + b"]}" * depth

    def _make_chain_yaml(depth: int) -> bytes:
        parts = [f"children:\n{'  ' * i}- " for i in range(depth)]
        parts.append("{}\n")
        return "".join(parts).encode()

    # Depth 256 -> 513 containers (innermost `{}` at depth 512 == MAX_MODEL_DEPTH): succeeds across
    # DemandSink JSON path and TreeTape/CapturedVal path (Python dict, JSON5, JSON array).
    assert PureChain.model_validate(_make_chain_py(256)) is not None
    assert PureChain.model_validate_json(_make_chain_json(256)) is not None
    assert PureChain.model_validate_bytes(_make_chain_json(256), "json5") is not None
    assert len(PureChain.model_validate_many(b"[" + _make_chain_json(256) + b"]", "json")) == 1

    # Depth 257 -> container #514 at depth 513 > MAX_MODEL_DEPTH: SturyLimitError everywhere.
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        PureChain.model_validate(_make_chain_py(257))
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        PureChain.model_validate_json(_make_chain_json(257))
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        PureChain.model_validate_bytes(_make_chain_json(257), "json5")
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        PureChain.model_validate_many(b"[" + _make_chain_json(257) + b"]", "json")
    # Deeply nested JSON (600 levels) without Union/Any also aborts cleanly with SturyLimitError.
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        PureChain.model_validate_json(_make_chain_json(600))
    # YAML parses cleanly within its 128-level parser limit and rejects deeper nesting.
    assert PureChain.model_validate_bytes(_make_chain_yaml(40), "yaml") is not None
    with pytest.raises(stury.SturyError):
        PureChain.model_validate_bytes(_make_chain_yaml(257), "yaml")

    # Scalar leaf inside container #513 (depth 513 > MAX_MODEL_DEPTH) also matches across all paths.
    class PureChainVal(Model):
        v: int = 0
        children: list[PureChainVal] = Field(default_factory=list)

    PureChainVal.model_rebuild(_types_namespace={"PureChainVal": PureChainVal})

    def _make_val_py(depth: int) -> dict[str, Any]:
        cur: dict[str, Any] = {"v": 1}
        for _ in range(depth):
            cur = {"children": [cur]}
        return cur

    def _make_val_json(depth: int) -> bytes:
        return b'{"children":[' * depth + b'{"v":1}' + b"]}" * depth

    assert PureChainVal.model_validate(_make_val_py(255)) is not None
    assert PureChainVal.model_validate_json(_make_val_json(255)) is not None
    assert PureChainVal.model_validate_bytes(_make_val_json(255), "json5") is not None
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        PureChainVal.model_validate(_make_val_py(256))
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        PureChainVal.model_validate_json(_make_val_json(256))
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        PureChainVal.model_validate_bytes(_make_val_json(256), "json5")

    # Enclosing DemandSink JSON path Struct/List frames (400 deep) + nested Frame::Capture enforce combined
    # depth against MAX_MODEL_DEPTH identically across the DemandSink JSON path and TreeTape/CapturedVal path (JSON5 / array).
    class ChainWithAny(Model):
        children: list[ChainWithAny]
        extra_any: Any = None

    ChainWithAny.model_rebuild(_types_namespace={"ChainWithAny": ChainWithAny})

    def _make_any_json(arr_depth: int, inner_scalar: bytes = b"") -> bytes:
        return (
            b'{"children":[' * 200
            + b'{"children":[],"extra_any":'
            + b"[" * arr_depth
            + inner_scalar
            + b"]" * arr_depth
            + b"}"
            + b"]}" * 200
        )

    # 401 enclosing containers + 112 arrays = 513 containers (innermost `[]` at depth 512): succeeds.
    any_ok = _make_any_json(112)
    assert ChainWithAny.model_validate_json(any_ok) is not None
    assert ChainWithAny.model_validate_bytes(any_ok, "json5") is not None
    assert len(ChainWithAny.model_validate_many(b"[" + any_ok + b"]", "json")) == 1

    # 401 enclosing + 113 arrays (514 containers, depth 513), 112 + scalar (depth 513), and 120 arrays: fail.
    for combined_json in (_make_any_json(113), _make_any_json(112, b"1"), _make_any_json(120)):
        with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
            ChainWithAny.model_validate_json(combined_json)
        with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
            ChainWithAny.model_validate_bytes(combined_json, "json5")
        with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
            ChainWithAny.model_validate_many(b"[" + combined_json + b"]", "json")

    # 2c. `extra="allow"` at depth 401 (inner struct at depth 400) enforces exact 512/513 boundary
    #     across the DemandSink JSON path and TreeTape/CapturedVal path (JSON5 / JSON array), and scalar extra at depth 513
    #     matches across model_validate + DemandSink JSON path + TreeTape/CapturedVal path.
    class ChainWithExtra(Model):
        model_config: ConfigDict = {"extra": "allow"}
        children: list[ChainWithExtra] = Field(default_factory=list)

    ChainWithExtra.model_rebuild(_types_namespace={"ChainWithExtra": ChainWithExtra})

    def _make_extra_json(arr_depth: int, inner_scalar: bytes = b"") -> bytes:
        return (
            b'{"children":[' * 200
            + b'{"ext":'
            + b"[" * arr_depth
            + inner_scalar
            + b"]" * arr_depth
            + b"}"
            + b"]}" * 200
        )

    extra_ok = _make_extra_json(112)
    assert ChainWithExtra.model_validate_json(extra_ok) is not None
    assert ChainWithExtra.model_validate_bytes(extra_ok, "json5") is not None
    assert len(ChainWithExtra.model_validate_many(b"[" + extra_ok + b"]", "json")) == 1

    for extra_bad in (_make_extra_json(113), _make_extra_json(112, b"1"), _make_extra_json(120)):
        with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
            ChainWithExtra.model_validate_json(extra_bad)
        with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
            ChainWithExtra.model_validate_bytes(extra_bad, "json5")
        with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
            ChainWithExtra.model_validate_many(b"[" + extra_bad + b"]", "json")

    def _make_extra_scalar_py(depth: int) -> dict[str, Any]:
        cur: dict[str, Any] = {"ext": 1}
        for _ in range(depth):
            cur = {"children": [cur]}
        return cur

    def _make_extra_scalar_json(depth: int) -> bytes:
        return b'{"children":[' * depth + b'{"ext":1}' + b"]}" * depth

    assert ChainWithExtra.model_validate(_make_extra_scalar_py(255)) is not None
    assert ChainWithExtra.model_validate_json(_make_extra_scalar_json(255)) is not None
    assert ChainWithExtra.model_validate_bytes(_make_extra_scalar_json(255), "json5") is not None
    assert (
        len(ChainWithExtra.model_validate_many(b"[" + _make_extra_scalar_json(255) + b"]", "json"))
        == 1
    )
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        ChainWithExtra.model_validate(_make_extra_scalar_py(256))
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        ChainWithExtra.model_validate_json(_make_extra_scalar_json(256))
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        ChainWithExtra.model_validate_bytes(_make_extra_scalar_json(256), "json5")
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        ChainWithExtra.model_validate_many(b"[" + _make_extra_scalar_json(256) + b"]", "json")

    # 2d. `@field_validator(mode="before")` on an `Any` field enforces child depth identically.
    class ChainWithBeforeField(Model):
        children: list[ChainWithBeforeField] = Field(default_factory=list)
        payload: Any = None

        @field_validator("payload", mode="before")
        @classmethod
        def _pass(cls, v: Any) -> Any:
            return v

    ChainWithBeforeField.model_rebuild(
        _types_namespace={"ChainWithBeforeField": ChainWithBeforeField}
    )

    def _make_before_json(arr_depth: int) -> bytes:
        return (
            b'{"children":[' * 200
            + b'{"payload":'
            + b"[" * arr_depth
            + b"]" * arr_depth
            + b"}"
            + b"]}" * 200
        )

    assert ChainWithBeforeField.model_validate_json(_make_before_json(112)) is not None
    assert ChainWithBeforeField.model_validate_bytes(_make_before_json(112), "json5") is not None
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        ChainWithBeforeField.model_validate_json(_make_before_json(113))
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        ChainWithBeforeField.model_validate_bytes(_make_before_json(113), "json5")

    # 2e. Recursive model with `@model_validator(mode="wrap")` matches exact MAX_MODEL_DEPTH = 512
    #     parity without double-incrementing `ctx.depth`.
    class WrapChain(Model):
        children: list[WrapChain] = Field(default_factory=list)

        @model_validator(mode="wrap")
        @classmethod
        def _wrap(cls, v: Any, handler: Any) -> Any:
            return handler(v)

    WrapChain.model_rebuild(_types_namespace={"WrapChain": WrapChain})

    assert WrapChain.model_validate(_make_chain_py(256)) is not None
    assert WrapChain.model_validate_json(_make_chain_json(256)) is not None
    assert WrapChain.model_validate_bytes(_make_chain_json(256), "json5") is not None
    assert len(WrapChain.model_validate_many(b"[" + _make_chain_json(256) + b"]", "json")) == 1
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        WrapChain.model_validate(_make_chain_py(257))
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        WrapChain.model_validate_json(_make_chain_json(257))
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        WrapChain.model_validate_bytes(_make_chain_json(257), "json5")
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        WrapChain.model_validate_many(b"[" + _make_chain_json(257) + b"]", "json")

    class WrapChainNoDef(Model):
        children: list[WrapChainNoDef]

        @model_validator(mode="wrap")
        @classmethod
        def _wrap(cls, v: Any, handler: Any) -> Any:
            return handler(v)

    WrapChainNoDef.model_rebuild(_types_namespace={"WrapChainNoDef": WrapChainNoDef})

    assert WrapChainNoDef.model_validate(_make_nodef_py(255)) is not None
    assert WrapChainNoDef.model_validate_json(_make_nodef_json(255)) is not None
    assert WrapChainNoDef.model_validate_bytes(_make_nodef_json(255), "json5") is not None
    assert (
        len(WrapChainNoDef.model_validate_many(b"[" + _make_nodef_json(255) + b"]", "json")) == 1
    )
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        WrapChainNoDef.model_validate(_make_nodef_py(256))
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        WrapChainNoDef.model_validate_json(_make_nodef_json(256))
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        WrapChainNoDef.model_validate_bytes(_make_nodef_json(256), "json5")
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        WrapChainNoDef.model_validate_many(b"[" + _make_nodef_json(256) + b"]", "json")

    # 3. YAML `<<` merge anchor containing duplicate keys under duplicate_keys="last" and "first".
    yaml_merge_dup = b"base: &b\n  x: 1\n  x: 2\n<<: *b\n"

    class MergeLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        x: int

    class MergeFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        x: int

    assert MergeLast.model_validate_bytes(yaml_merge_dup, "yaml").x == 2
    assert MergeFirst.model_validate_bytes(yaml_merge_dup, "yaml").x == 1
    assert (
        MergeFirst.model_validate_bytes(
            yaml_merge_dup, "yaml", options={"duplicates": "last"}
        ).x
        == 2
    )
    assert (
        MergeLast.model_validate_bytes(
            yaml_merge_dup, "yaml", options={"duplicates": "first"}
        ).x
        == 1
    )

    # 3b. TreeTape/CapturedVal path YAML `uniform_dup_mode` coverage: mixed nested structs, mixed Union, and
    #     struct-free TypeAdapter(dict[str, int]) with options={"duplicates": ...}.
    class InnerLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        x: int

    class OuterFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        a: int
        inner: InnerLast

    mixed_nested_yaml = b"a: 1\na: 2\ninner:\n  x: 10\n  x: 20\n"
    mixed_nested_json = b'{"a": 1, "a": 2, "inner": {"x": 10, "x": 20}}'
    mn_y = OuterFirst.model_validate_bytes(mixed_nested_yaml, "yaml")
    mn_j = OuterFirst.model_validate_json(mixed_nested_json)
    assert (mn_y.a, mn_y.inner.x) == (1, 20)
    assert (mn_j.a, mn_j.inner.x) == (1, 20)

    mn_ov_first = OuterFirst.model_validate_bytes(
        mixed_nested_yaml, "yaml", options={"duplicates": "first"}
    )
    assert (mn_ov_first.a, mn_ov_first.inner.x) == (1, 10)
    mn_ov_last = OuterFirst.model_validate_bytes(
        mixed_nested_yaml, "yaml", options={"duplicates": "last"}
    )
    assert (mn_ov_last.a, mn_ov_last.inner.x) == (2, 20)
    with pytest.raises(SturyValidationError) as exc_mn_ref:
        OuterFirst.model_validate_bytes(
            mixed_nested_yaml, "yaml", options={"duplicates": "refuse"}
        )
    assert any(e["type"] == "duplicate_key" for e in exc_mn_ref.value.errors())

    class UnionFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        kind: Literal["first"]
        x: int

    class UnionLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        kind: Literal["last"]
        x: int

    ta_mix_union = TypeAdapter(Union[UnionFirst, UnionLast])
    uf_yaml = b"kind: first\nx: 1\nx: 2\n"
    ul_yaml = b"kind: last\nx: 1\nx: 2\n"
    uf_res = ta_mix_union.validate_bytes(uf_yaml, "yaml")
    ul_res = ta_mix_union.validate_bytes(ul_yaml, "yaml")
    assert isinstance(uf_res, UnionFirst) and uf_res.x == 1
    assert isinstance(ul_res, UnionLast) and ul_res.x == 2
    assert ta_mix_union.validate_json(b'{"kind": "first", "x": 1, "x": 2}').x == 1
    assert ta_mix_union.validate_json(b'{"kind": "last", "x": 1, "x": 2}').x == 2
    assert (
        ta_mix_union.validate_bytes(uf_yaml, "yaml", options={"duplicates": "last"}).x == 2
    )
    assert (
        ta_mix_union.validate_bytes(ul_yaml, "yaml", options={"duplicates": "first"}).x == 1
    )

    ta_dict_int = TypeAdapter(dict[str, int])
    dup_dict_yaml = b"a: 1\na: 2\n"
    assert ta_dict_int.validate_bytes(dup_dict_yaml, "yaml") == {"a": 2}
    assert ta_dict_int.validate_bytes(
        dup_dict_yaml, "yaml", options={"duplicates": "first"}
    ) == {"a": 1}
    assert ta_dict_int.validate_bytes(
        dup_dict_yaml, "yaml", options={"duplicates": "last"}
    ) == {"a": 2}
    with pytest.raises(SturyValidationError) as exc_dict_ref:
        ta_dict_int.validate_bytes(dup_dict_yaml, "yaml", options={"duplicates": "refuse"})
    dict_ref_errs = exc_dict_ref.value.errors()
    assert len(dict_ref_errs) == 1
    assert tuple(dict_ref_errs[0]["loc"]) == ("a",)
    assert dict_ref_errs[0]["type"] == "duplicate_key"

    ta_dict_any = TypeAdapter(dict[str, Any])
    assert ta_dict_any.validate_bytes(yaml_merge_dup, "yaml")["x"] == 2
    assert (
        ta_dict_any.validate_bytes(yaml_merge_dup, "yaml", options={"duplicates": "first"})["x"]
        == 1
    )

    # 4. AliasPath duplicate prefix keys under duplicate_keys="refuse", and shared direct-field
    #    (AliasChoices priority > 0) + AliasPath prefix across the DemandSink JSON path and TreeTape/CapturedVal path (YAML).
    class MetaRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        x: int = Field(validation_alias=AliasPath("meta", "x"))

    for fn in (
        lambda: MetaRefuse.model_validate_json(b'{"meta": {"x": 1}, "meta": {"x": 2}}'),
        lambda: MetaRefuse.model_validate_bytes(b"meta:\n  x: 1\nmeta:\n  x: 2\n", "yaml"),
    ):
        with pytest.raises(SturyValidationError) as exc_pref:
            fn()
        errs = exc_pref.value.errors()
        assert any(e["type"] == "duplicate_key" and tuple(e["loc"]) == ("meta",) for e in errs)

    for fn in (
        lambda: MetaRefuse.model_validate_json(b'{"meta": {"x": 1, "x": 2}}'),
        lambda: MetaRefuse.model_validate_bytes(b"meta:\n  x: 1\n  x: 2\n", "yaml"),
    ):
        with pytest.raises(SturyValidationError) as exc_inner:
            fn()
        errs = exc_inner.value.errors()
        assert any(e["type"] == "duplicate_key" and tuple(e["loc"]) == ("x",) for e in errs)

    class SharedAliasChoiceFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        meta: dict[str, int] = Field(validation_alias=AliasChoices("primary_meta", "meta"))
        x: int = Field(validation_alias=AliasPath("meta", "x"))

    class SharedAliasChoiceLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        meta: dict[str, int] = Field(validation_alias=AliasChoices("primary_meta", "meta"))
        x: int = Field(validation_alias=AliasPath("meta", "x"))

    # Higher-priority direct alias before lower-priority shared key (priority > 0): both direct and AliasPath win.
    for cls in (SharedAliasChoiceFirst, SharedAliasChoiceLast):
        j1 = cls.model_validate_json(b'{"primary_meta": {"x": 100}, "meta": {"x": 2}}')
        y1 = cls.model_validate_bytes(
            b"primary_meta:\n  x: 100\nmeta:\n  x: 2\n", "yaml"
        )
        assert j1.meta == {"x": 100} and j1.x == 2
        assert y1.meta == {"x": 100} and y1.x == 2

        j2 = cls.model_validate_json(b'{"meta": {"x": 2}, "primary_meta": {"x": 100}}')
        y2 = cls.model_validate_bytes(
            b"meta:\n  x: 2\nprimary_meta:\n  x: 100\n", "yaml"
        )
        assert j2.meta == {"x": 100} and j2.x == 2
        assert y2.meta == {"x": 100} and y2.x == 2

    # Duplicate shared prefix key with higher-priority direct alias present.
    dup_shared_json = b'{"primary_meta": {"x": 100}, "meta": {"x": 2}, "meta": {"x": 3}}'
    dup_shared_yaml = b"primary_meta:\n  x: 100\nmeta:\n  x: 2\nmeta:\n  x: 3\n"
    sf_j = SharedAliasChoiceFirst.model_validate_json(dup_shared_json)
    sf_y = SharedAliasChoiceFirst.model_validate_bytes(dup_shared_yaml, "yaml")
    assert sf_j.meta == {"x": 100} and sf_j.x == 2
    assert sf_y.meta == {"x": 100} and sf_y.x == 2

    sl_j = SharedAliasChoiceLast.model_validate_json(dup_shared_json)
    sl_y = SharedAliasChoiceLast.model_validate_bytes(dup_shared_yaml, "yaml")
    assert sl_j.meta == {"x": 100} and sl_j.x == 3
    assert sl_y.meta == {"x": 100} and sl_y.x == 3

    # 5. dict[int, str] min_length/max_length with coerced key collisions {"01": "a", "1": "b"}.
    class CoercedMinDict(Model):
        m: dict[int, str] = Field(min_length=2)

    class CoercedMaxDict(Model):
        m: dict[int, str] = Field(max_length=1)

    for fn in (
        lambda: CoercedMinDict.model_validate_json(b'{"m": {"01": "a", "1": "b"}}'),
        lambda: CoercedMinDict.model_validate({"m": {"01": "a", "1": "b"}}),
        lambda: CoercedMinDict.model_validate_bytes(b'm:\n  "01": a\n  "1": b\n', "yaml"),
    ):
        with pytest.raises(SturyValidationError) as exc_cmin:
            fn()
        errs = exc_cmin.value.errors()
        assert len(errs) == 1
        assert tuple(errs[0]["loc"]) == ("m",)
        assert errs[0]["type"] == "too_short"

    for res in (
        CoercedMaxDict.model_validate_json(b'{"m": {"01": "a", "1": "b"}}'),
        CoercedMaxDict.model_validate({"m": {"01": "a", "1": "b"}}),
        CoercedMaxDict.model_validate_bytes(b'm:\n  "01": a\n  "1": b\n', "yaml"),
    ):
        assert res.m == {1: "b"}

    # Invalid value entry still avoids spurious `too_short` on dict[int, int].
    class CoercedMinIntDict(Model):
        m: dict[int, int] = Field(min_length=2)

    for fn in (
        lambda: CoercedMinIntDict.model_validate_json(b'{"m": {"01": "bad", "1": 2}}'),
        lambda: CoercedMinIntDict.model_validate({"m": {"01": "bad", "1": 2}}),
        lambda: CoercedMinIntDict.model_validate_bytes(b'm:\n  "01": bad\n  "1": 2\n', "yaml"),
    ):
        with pytest.raises(SturyValidationError) as exc_cinv:
            fn()
        errs = exc_cinv.value.errors()
        assert len(errs) == 1
        assert tuple(errs[0]["loc"]) == ("m", "01")
        assert errs[0]["type"] != "too_short"


def test_any_extra_duplicates_passthrough_enum_set_dataclass_and_wrap_depth() -> None:
    # 1. PlanNode::Any and extra="allow" honor duplicate_keys="first" and "refuse" on nested
    #    objects across the DemandSink JSON path and TreeTape/CapturedVal path (YAML).
    ta_any = TypeAdapter(Any)
    for fn in (
        lambda: ta_any.validate_bytes(b'{"x": 1, "x": 2}', "json", options={"duplicates": "refuse"}),
        lambda: ta_any.validate_bytes(b"x: 1\nx: 2\n", "yaml", options={"duplicates": "refuse"}),
    ):
        with pytest.raises(SturyValidationError) as exc_any_ref:
            fn()
        errs = exc_any_ref.value.errors()
        assert len(errs) == 1
        assert tuple(errs[0]["loc"]) == ("x",)
        assert errs[0]["type"] == "duplicate_key"

    for fn in (
        lambda: ta_any.validate_bytes(
            b'{"a": [{"x": 1, "x": 2}]}', "json", options={"duplicates": "refuse"}
        ),
        lambda: ta_any.validate_bytes(
            b"a:\n  - x: 1\n    x: 2\n", "yaml", options={"duplicates": "refuse"}
        ),
    ):
        with pytest.raises(SturyValidationError) as exc_any_deep:
            fn()
        errs = exc_any_deep.value.errors()
        assert len(errs) == 1
        assert tuple(errs[0]["loc"]) == ("a", 0, "x")
        assert errs[0]["type"] == "duplicate_key"

    assert ta_any.validate_bytes(
        b'{"x": 1, "x": 2}', "json", options={"duplicates": "first"}
    ) == {"x": 1}
    assert ta_any.validate_bytes(
        b"x: 1\nx: 2\n", "yaml", options={"duplicates": "first"}
    ) == {"x": 1}

    ta_dict_any = TypeAdapter(dict[str, Any])
    assert ta_dict_any.validate_bytes(
        b'{"a": {"x": 1, "x": 2}}', "json", options={"duplicates": "first"}
    ) == {"a": {"x": 1}}
    assert ta_dict_any.validate_bytes(
        b"a:\n  x: 1\n  x: 2\n", "yaml", options={"duplicates": "first"}
    ) == {"a": {"x": 1}}
    for fn in (
        lambda: ta_dict_any.validate_bytes(
            b'{"a": {"x": 1, "x": 2}}', "json", options={"duplicates": "refuse"}
        ),
        lambda: ta_dict_any.validate_bytes(
            b"a:\n  x: 1\n  x: 2\n", "yaml", options={"duplicates": "refuse"}
        ),
    ):
        with pytest.raises(SturyValidationError) as exc_da_ref:
            fn()
        errs = exc_da_ref.value.errors()
        assert len(errs) == 1
        assert tuple(errs[0]["loc"]) == ("a", "x")
        assert errs[0]["type"] == "duplicate_key"

    class ExtraAllowRefuse(Model):
        model_config: ConfigDict = {"extra": "allow", "duplicate_keys": "refuse"}

    for fn in (
        lambda: ExtraAllowRefuse.model_validate_json(b'{"ext": {"x": 1, "x": 2}}'),
        lambda: ExtraAllowRefuse.model_validate_bytes(b"ext:\n  x: 1\n  x: 2\n", "yaml"),
    ):
        with pytest.raises(SturyValidationError) as exc_ext_ref:
            fn()
        errs = exc_ext_ref.value.errors()
        assert len(errs) == 1
        assert tuple(errs[0]["loc"]) == ("ext", "x")
        assert errs[0]["type"] == "duplicate_key"

    class ExtraAllowFirst(Model):
        model_config: ConfigDict = {"extra": "allow", "duplicate_keys": "first"}

    assert (
        ExtraAllowFirst.model_validate_json(b'{"ext": {"x": 1, "x": 2}}').model_dump()
        == {"ext": {"x": 1}}
    )
    assert (
        ExtraAllowFirst.model_validate_bytes(b"ext:\n  x: 1\n  x: 2\n", "yaml").model_dump()
        == {"ext": {"x": 1}}
    )

    class AnyFieldRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        payload: Any

    for fn in (
        lambda: AnyFieldRefuse.model_validate_json(b'{"payload": {"x": 1, "x": 2}}'),
        lambda: AnyFieldRefuse.model_validate_bytes(b"payload:\n  x: 1\n  x: 2\n", "yaml"),
    ):
        with pytest.raises(SturyValidationError) as exc_af_ref:
            fn()
        errs = exc_af_ref.value.errors()
        assert len(errs) == 1
        assert tuple(errs[0]["loc"]) == ("payload", "x")
        assert errs[0]["type"] == "duplicate_key"

    class AnyFieldFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        payload: Any

    assert AnyFieldFirst.model_validate_json(b'{"payload": {"x": 1, "x": 2}}').payload == {"x": 1}
    assert (
        AnyFieldFirst.model_validate_bytes(b"payload:\n  x: 1\n  x: 2\n", "yaml").payload
        == {"x": 1}
    )

    # 2. Already-validated _ModelBase instance passthrough with @model_validator(mode="wrap" | "before").
    wrap_calls: list[str] = []

    class WrapItem(Model):
        x: int

        @model_validator(mode="wrap")
        @classmethod
        def _wrap(cls, v: Any, handler: Any) -> Any:
            wrap_calls.append("wrap")
            return handler(v)

        @model_validator(mode="after")
        def _after(self) -> WrapItem:
            wrap_calls.append("after")
            if self.x < 0:
                raise ValueError("x must be non-negative")
            return self

    class BeforeItem(Model):
        x: int

        @model_validator(mode="before")
        @classmethod
        def _before(cls, v: Any) -> Any:
            wrap_calls.append("before")
            return v

        @model_validator(mode="after")
        def _after(self) -> BeforeItem:
            wrap_calls.append("before_after")
            if self.x < 0:
                raise ValueError("x must be non-negative")
            return self

    class BoxWrap(Model):
        item: WrapItem

    class BoxBefore(Model):
        item: BeforeItem

    w_it = WrapItem(x=5)
    b_it = BeforeItem(x=7)
    wrap_calls.clear()
    assert WrapItem.model_validate(w_it) is w_it
    assert BoxWrap(item=w_it).item is w_it
    assert BeforeItem.model_validate(b_it) is b_it
    assert BoxBefore(item=b_it).item is b_it
    assert wrap_calls == [
        "wrap",
        "after",
        "wrap",
        "after",
        "before",
        "before_after",
        "before",
        "before_after",
    ]

    # Mutated instance failing `after` emits `value_error` (not `model_type`).
    w_it.x = -1
    with pytest.raises(SturyValidationError) as exc_after:
        WrapItem.model_validate(w_it)
    assert [e["type"] for e in exc_after.value.errors()] == ["value_error"]
    w_it.x = 5

    # Retry-style wrap validator calling handler(...) twice reflects the final call's exactness.
    class LaxBytesFirst(Model):
        v: bytes

    class RetryModel(Model):
        v: int

        @model_validator(mode="wrap")
        @classmethod
        def _retry(cls, v: Any, handler: Any) -> Any:
            if isinstance(v, dict) and v.get("v") == "retry":
                _ = handler({"v": "1"})  # Lax
                return handler({"v": 2})  # Exact
            return handler(v)

    retry_res = TypeAdapter(Union[LaxBytesFirst, RetryModel]).validate_python({"v": "retry"})
    assert isinstance(retry_res, RetryModel) and retry_res.v == 2

    # 3. PlanNode::Enum propagates fatal exceptions (e.g. SturyLimitError from _missing_) verbatim.
    class FatalEnum(enum.Enum):
        OK = "ok"

        @classmethod
        def _missing_(cls, value: object) -> Any:
            if value == "boom":
                raise stury.SturyLimitError("enum limit exploded")
            return None

    ta_enum = TypeAdapter(FatalEnum)
    assert ta_enum.validate_python("ok") is FatalEnum.OK
    with pytest.raises(stury.SturyLimitError, match="enum limit exploded"):
        ta_enum.validate_python("boom")
    with pytest.raises(stury.SturyLimitError, match="enum limit exploded"):
        ta_enum.validate_json(b'"boom"')

    ta_enum_union = TypeAdapter(Union[FatalEnum, str])
    assert ta_enum_union.validate_python("other") == "other"
    with pytest.raises(stury.SturyLimitError, match="enum limit exploded"):
        ta_enum_union.validate_python("boom")
    with pytest.raises(stury.SturyLimitError, match="enum limit exploded"):
        ta_enum_union.validate_json(b'"boom"')

    # 4. set / frozenset min_length avoids spurious `too_short` when an element fails validation,
    #    while deduplicated valid items still trigger `too_short`.
    class SetMinLen(Model):
        s: set[int] = Field(min_length=2)

    class FrozenSetMinLen(Model):
        s: frozenset[int] = Field(min_length=2)

    for cls in (SetMinLen, FrozenSetMinLen):
        for fn in (
            lambda c=cls: c.model_validate({"s": [1, "bad"]}),
            lambda c=cls: c.model_validate_json(b'{"s": [1, "bad"]}'),
            lambda c=cls: c.model_validate_bytes(b"s:\n  - 1\n  - bad\n", "yaml"),
        ):
            with pytest.raises(SturyValidationError) as exc_s:
                fn()
            errs = exc_s.value.errors()
            assert len(errs) == 1
            assert tuple(errs[0]["loc"]) == ("s", 1)
            assert errs[0]["type"] == "int_type"

        for fn in (
            lambda c=cls: c.model_validate({"s": [1, 1]}),
            lambda c=cls: c.model_validate_json(b'{"s": [1, 1]}'),
            lambda c=cls: c.model_validate_bytes(b"s:\n  - 1\n  - 1\n", "yaml"),
        ):
            with pytest.raises(SturyValidationError) as exc_dup:
                fn()
            errs = exc_dup.value.errors()
            assert len(errs) == 1
            assert tuple(errs[0]["loc"]) == ("s",)
            assert errs[0]["type"] == "too_short"

    # 5. dataclass __post_init__ ValueError routed through handle_hook_err (incl. inside Union).
    @dataclasses.dataclass
    class Positive:
        x: int

        def __post_init__(self) -> None:
            if self.x <= 0:
                raise ValueError("x must be positive")

    class Fallback(Model):
        x: int

    with pytest.raises(SturyValidationError) as exc_pos:
        TypeAdapter(Positive).validate_python({"x": -1})
    assert [e["type"] for e in exc_pos.value.errors()] == ["value_error"]
    with pytest.raises(SturyValidationError) as exc_pos_json:
        TypeAdapter(Positive).validate_json(b'{"x": -1}')
    assert [e["type"] for e in exc_pos_json.value.errors()] == ["value_error"]

    ta_dc_union = TypeAdapter(Union[Positive, Fallback])
    pos_ok = ta_dc_union.validate_python({"x": 3})
    assert isinstance(pos_ok, Positive) and pos_ok.x == 3
    fb_py = ta_dc_union.validate_python({"x": -1})
    assert isinstance(fb_py, Fallback) and fb_py.x == -1
    fb_json = ta_dc_union.validate_json(b'{"x": -1}')
    assert isinstance(fb_json, Fallback) and fb_json.x == -1

    # 6a. @field_validator(mode="wrap") hitting MAX_MODEL_DEPTH propagates SturyLimitError verbatim.
    class WrapFieldChain(Model):
        children: list[WrapFieldChain] = Field(default_factory=list)

        @field_validator("children", mode="wrap")
        @classmethod
        def _wrap_children(cls, v: Any, handler: Any) -> Any:
            return handler(v)

    WrapFieldChain.model_rebuild(_types_namespace={"WrapFieldChain": WrapFieldChain})

    def _make_chain_py(depth: int) -> dict[str, Any]:
        cur: dict[str, Any] = {}
        for _ in range(depth):
            cur = {"children": [cur]}
        return cur

    def _make_chain_json(depth: int) -> bytes:
        return b'{"children":[' * depth + b"{}" + b"]}" * depth

    assert WrapFieldChain.model_validate(_make_chain_py(256)) is not None
    assert WrapFieldChain.model_validate_json(_make_chain_json(256)) is not None
    assert WrapFieldChain.model_validate_bytes(_make_chain_json(256), "json5") is not None
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        WrapFieldChain.model_validate(_make_chain_py(257))
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        WrapFieldChain.model_validate_json(_make_chain_json(257))
    with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
        WrapFieldChain.model_validate_bytes(_make_chain_json(257), "json5")

    # 6b. SmartUnion aborts immediately on SturyLimitError without running later arms' hooks.
    fallback_hook_runs = 0

    class FallbackWithHook(Model):
        children: Any = None

        @model_validator(mode="before")
        @classmethod
        def _record(cls, v: Any) -> Any:
            nonlocal fallback_hook_runs
            fallback_hook_runs += 1
            return v

    ta_limit_union = TypeAdapter(Union[WrapFieldChain, FallbackWithHook])
    for fn in (
        lambda: ta_limit_union.validate_python(_make_chain_py(257)),
        lambda: ta_limit_union.validate_json(_make_chain_json(257)),
        lambda: ta_limit_union.validate_bytes(_make_chain_json(257), "json5"),
    ):
        fallback_hook_runs = 0
        with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
            fn()
        assert fallback_hook_runs == 0

    # 7. DemandSink JSON path on_open wrong container error codes match model_validate parity.
    class InnerM(Model):
        k: int

    class ContainerParity(Model):
        i: int = 0
        s: str = ""
        lst: list[int] = Field(default_factory=list)
        st: set[int] = Field(default_factory=set)
        fst: frozenset[int] = Field(default_factory=frozenset)
        tup: tuple[int, ...] = ()
        dct: dict[str, int] = Field(default_factory=dict)
        sub: InnerM | None = None

    parity_cases: list[tuple[dict[str, Any], bytes, str]] = [
        ({"i": [1]}, b'{"i": [1]}', "int_type"),
        ({"s": {"a": 1}}, b'{"s": {"a": 1}}', "string_type"),
        ({"lst": {"a": 1}}, b'{"lst": {"a": 1}}', "list_type"),
        ({"st": {"a": 1}}, b'{"st": {"a": 1}}', "set_type"),
        ({"fst": {"a": 1}}, b'{"fst": {"a": 1}}', "frozen_set_type"),
        ({"tup": {"a": 1}}, b'{"tup": {"a": 1}}', "tuple_type"),
        ({"dct": [1]}, b'{"dct": [1]}', "dict_type"),
    ]
    for py_in, json_in, expected_code in parity_cases:
        with pytest.raises(SturyValidationError) as exc_py:
            ContainerParity.model_validate(py_in)
        with pytest.raises(SturyValidationError) as exc_js:
            ContainerParity.model_validate_json(json_in)
        assert exc_py.value.errors()[0]["type"] == expected_code
        assert exc_js.value.errors()[0]["type"] == expected_code

    class RequiredSub(Model):
        sub: InnerM

    with pytest.raises(SturyValidationError) as exc_sub_py:
        RequiredSub.model_validate({"sub": [1]})
    with pytest.raises(SturyValidationError) as exc_sub_js:
        RequiredSub.model_validate_json(b'{"sub": [1]}')
    assert exc_sub_py.value.errors()[0]["type"] == "model_type"
    assert exc_sub_js.value.errors()[0]["type"] == "model_type"


def test_nested_any_hooks_empty_stream_and_container_enum_duplicates() -> None:
    # 1. PlanNode::Any inside nested Inner(duplicate_keys="refuse" | "first") under
    #    Outer(duplicate_keys="last") and vice versa across the DemandSink JSON path and TreeTape/CapturedVal path (YAML).
    class InnerRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        payload: Any

    class InnerFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        payload: Any

    class InnerLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        payload: Any

    class OuterLastWithRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        top: Any = None
        inner: InnerRefuse

    class OuterLastWithFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        top: Any = None
        inner: InnerFirst

    class OuterRefuseWithLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        top: Any = None
        inner: InnerLast

    class OuterRefuseWithFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        top: Any = None
        inner: InnerFirst

    # Outer(last) -> Inner(refuse): duplicate inside inner.payload fails, duplicate inside top succeeds.
    for fn in (
        lambda: OuterLastWithRefuse.model_validate_json(
            b'{"top": {"y": 1, "y": 2}, "inner": {"payload": {"x": 1, "x": 2}}}'
        ),
        lambda: OuterLastWithRefuse.model_validate_bytes(
            b"top:\n  y: 1\n  y: 2\ninner:\n  payload:\n    x: 1\n    x: 2\n",
            "yaml",
        ),
    ):
        with pytest.raises(SturyValidationError) as exc_ir:
            fn()
        errs = exc_ir.value.errors()
        assert len(errs) == 1
        assert tuple(errs[0]["loc"]) == ("inner", "payload", "x")
        assert errs[0]["type"] == "duplicate_key"

    for res in (
        OuterLastWithRefuse.model_validate_json(
            b'{"top": {"y": 1, "y": 2}, "inner": {"payload": {"x": 1}}}'
        ),
        OuterLastWithRefuse.model_validate_bytes(
            b"top:\n  y: 1\n  y: 2\ninner:\n  payload:\n    x: 1\n",
            "yaml",
        ),
    ):
        assert res.top == {"y": 2}
        assert res.inner.payload == {"x": 1}

    # Outer(last) -> Inner(first): inner keeps first, outer keeps last.
    for res in (
        OuterLastWithFirst.model_validate_json(
            b'{"top": {"y": 1, "y": 2}, "inner": {"payload": {"x": 1, "x": 2}}}'
        ),
        OuterLastWithFirst.model_validate_bytes(
            b"top:\n  y: 1\n  y: 2\ninner:\n  payload:\n    x: 1\n    x: 2\n",
            "yaml",
        ),
    ):
        assert res.top == {"y": 2}
        assert res.inner.payload == {"x": 1}

    # Vice versa: Outer(refuse) -> Inner(last) and Outer(refuse) -> Inner(first).
    for res in (
        OuterRefuseWithLast.model_validate_json(
            b'{"top": {"y": 1}, "inner": {"payload": {"x": 1, "x": 2}}}'
        ),
        OuterRefuseWithLast.model_validate_bytes(
            b"top:\n  y: 1\ninner:\n  payload:\n    x: 1\n    x: 2\n",
            "yaml",
        ),
    ):
        assert res.top == {"y": 1}
        assert res.inner.payload == {"x": 2}

    for res in (
        OuterRefuseWithFirst.model_validate_json(
            b'{"top": {"y": 1}, "inner": {"payload": {"x": 1, "x": 2}}}'
        ),
        OuterRefuseWithFirst.model_validate_bytes(
            b"top:\n  y: 1\ninner:\n  payload:\n    x: 1\n    x: 2\n",
            "yaml",
        ),
    ):
        assert res.top == {"y": 1}
        assert res.inner.payload == {"x": 1}

    for fn in (
        lambda: OuterRefuseWithLast.model_validate_json(
            b'{"top": {"y": 1, "y": 2}, "inner": {"payload": {"x": 1, "x": 2}}}'
        ),
        lambda: OuterRefuseWithLast.model_validate_bytes(
            b"top:\n  y: 1\n  y: 2\ninner:\n  payload:\n    x: 1\n    x: 2\n",
            "yaml",
        ),
    ):
        with pytest.raises(SturyValidationError) as exc_or:
            fn()
        errs = exc_or.value.errors()
        assert len(errs) == 1
        assert tuple(errs[0]["loc"]) == ("top", "y")
        assert errs[0]["type"] == "duplicate_key"

    # Caller options={"duplicates": ...} overrides nested model_config in both directions.
    for res in (
        OuterLastWithRefuse.model_validate_bytes(
            b'{"top": {"y": 1, "y": 2}, "inner": {"payload": {"x": 1, "x": 2}}}',
            "json",
            options={"duplicates": "first"},
        ),
        OuterLastWithRefuse.model_validate_bytes(
            b"top:\n  y: 1\n  y: 2\ninner:\n  payload:\n    x: 1\n    x: 2\n",
            "yaml",
            options={"duplicates": "first"},
        ),
    ):
        assert res.top == {"y": 1}
        assert res.inner.payload == {"x": 1}

    for fn in (
        lambda: OuterRefuseWithLast.model_validate_bytes(
            b'{"top": {"y": 1}, "inner": {"payload": {"x": 1, "x": 2}}}',
            "json",
            options={"duplicates": "refuse"},
        ),
        lambda: OuterRefuseWithLast.model_validate_bytes(
            b"top:\n  y: 1\ninner:\n  payload:\n    x: 1\n    x: 2\n",
            "yaml",
            options={"duplicates": "refuse"},
        ),
    ):
        with pytest.raises(SturyValidationError) as exc_ov:
            fn()
        errs = exc_ov.value.errors()
        assert len(errs) == 1
        assert tuple(errs[0]["loc"]) == ("inner", "payload", "x")
        assert errs[0]["type"] == "duplicate_key"

    # 2. duplicate_keys="refuse" | "first" (and options={"duplicates": ...}) with
    #    @model_validator(before/wrap) and @field_validator(before/wrap) across JSON and YAML.
    hook_seen: list[Any] = []

    class ModelBeforeRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        a: int
        nested: dict[str, int] = Field(default_factory=dict)

        @model_validator(mode="before")
        @classmethod
        def _before(cls, v: Any) -> Any:
            hook_seen.append(v)
            return v

    class ModelWrapRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        a: int
        nested: dict[str, int] = Field(default_factory=dict)

        @model_validator(mode="wrap")
        @classmethod
        def _wrap(cls, v: Any, handler: Any) -> Any:
            hook_seen.append(v)
            return handler(v)

    class ModelBeforeFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        a: int
        nested: dict[str, int] = Field(default_factory=dict)

        @model_validator(mode="before")
        @classmethod
        def _before(cls, v: Any) -> Any:
            hook_seen.append(v)
            return v

    class ModelWrapFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        a: int
        nested: dict[str, int] = Field(default_factory=dict)

        @model_validator(mode="wrap")
        @classmethod
        def _wrap(cls, v: Any, handler: Any) -> Any:
            hook_seen.append(v)
            return handler(v)

    class ModelBeforeLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        a: int

        @model_validator(mode="before")
        @classmethod
        def _before(cls, v: Any) -> Any:
            hook_seen.append(v)
            return v

    class ModelWrapLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        a: int

        @model_validator(mode="wrap")
        @classmethod
        def _wrap(cls, v: Any, handler: Any) -> Any:
            hook_seen.append(v)
            return handler(v)

    for cls in (ModelBeforeRefuse, ModelWrapRefuse):
        for fn in (
            lambda c=cls: c.model_validate_json(b'{"a": 1, "a": 2}'),
            lambda c=cls: c.model_validate_bytes(b"a: 1\na: 2\n", "yaml"),
        ):
            hook_seen.clear()
            with pytest.raises(SturyValidationError) as exc_mr:
                fn()
            errs = exc_mr.value.errors()
            assert len(errs) == 1
            assert tuple(errs[0]["loc"]) == ("a",)
            assert errs[0]["type"] == "duplicate_key"
            assert hook_seen == []

        for fn in (
            lambda c=cls: c.model_validate_json(b'{"a": 1, "nested": {"k": 1, "k": 2}}'),
            lambda c=cls: c.model_validate_bytes(
                b"a: 1\nnested:\n  k: 1\n  k: 2\n", "yaml"
            ),
        ):
            hook_seen.clear()
            with pytest.raises(SturyValidationError) as exc_mr_nested:
                fn()
            errs = exc_mr_nested.value.errors()
            assert len(errs) == 1
            assert tuple(errs[0]["loc"]) == ("nested", "k")
            assert errs[0]["type"] == "duplicate_key"
            assert hook_seen == []

    for cls in (ModelBeforeFirst, ModelWrapFirst):
        for res in (
            cls.model_validate_json(b'{"a": 1, "a": 2, "nested": {"k": 10, "k": 20}}'),
            cls.model_validate_bytes(
                b"a: 1\na: 2\nnested:\n  k: 10\n  k: 20\n", "yaml"
            ),
        ):
            assert res.a == 1
            assert res.nested == {"k": 10}

    for cls in (ModelBeforeLast, ModelWrapLast):
        for fn in (
            lambda c=cls: c.model_validate_bytes(
                b'{"a": 1, "a": 2}', "json", options={"duplicates": "refuse"}
            ),
            lambda c=cls: c.model_validate_bytes(
                b"a: 1\na: 2\n", "yaml", options={"duplicates": "refuse"}
            ),
        ):
            hook_seen.clear()
            with pytest.raises(SturyValidationError) as exc_ml_ref:
                fn()
            errs = exc_ml_ref.value.errors()
            assert len(errs) == 1
            assert tuple(errs[0]["loc"]) == ("a",)
            assert errs[0]["type"] == "duplicate_key"
            assert hook_seen == []

        for res in (
            cls.model_validate_bytes(
                b'{"a": 1, "a": 2}', "json", options={"duplicates": "first"}
            ),
            cls.model_validate_bytes(
                b"a: 1\na: 2\n", "yaml", options={"duplicates": "first"}
            ),
        ):
            assert res.a == 1

    class FieldBeforeRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        data: dict[str, int]

        @field_validator("data", mode="before")
        @classmethod
        def _before(cls, v: Any) -> Any:
            hook_seen.append(v)
            return v

    class FieldWrapRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        data: dict[str, int]

        @field_validator("data", mode="wrap")
        @classmethod
        def _wrap(cls, v: Any, handler: Any) -> Any:
            hook_seen.append(v)
            return handler(v)

    class FieldBeforeFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        data: dict[str, int]

        @field_validator("data", mode="before")
        @classmethod
        def _before(cls, v: Any) -> Any:
            hook_seen.append(v)
            return v

    class FieldWrapFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        data: dict[str, int]

        @field_validator("data", mode="wrap")
        @classmethod
        def _wrap(cls, v: Any, handler: Any) -> Any:
            hook_seen.append(v)
            return handler(v)

    class FieldBeforeLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        data: dict[str, int]

        @field_validator("data", mode="before")
        @classmethod
        def _before(cls, v: Any) -> Any:
            hook_seen.append(v)
            return v

    class FieldWrapLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        data: dict[str, int]

        @field_validator("data", mode="wrap")
        @classmethod
        def _wrap(cls, v: Any, handler: Any) -> Any:
            hook_seen.append(v)
            return handler(v)

    for cls in (FieldBeforeRefuse, FieldWrapRefuse):
        for fn in (
            lambda c=cls: c.model_validate_json(b'{"data": {"k": 1, "k": 2}}'),
            lambda c=cls: c.model_validate_bytes(b"data:\n  k: 1\n  k: 2\n", "yaml"),
        ):
            hook_seen.clear()
            with pytest.raises(SturyValidationError) as exc_fr:
                fn()
            errs = exc_fr.value.errors()
            assert len(errs) == 1
            assert tuple(errs[0]["loc"]) == ("data", "k")
            assert errs[0]["type"] == "duplicate_key"
            assert hook_seen == []

    for cls in (FieldBeforeFirst, FieldWrapFirst):
        for res in (
            cls.model_validate_json(b'{"data": {"k": 1, "k": 2}}'),
            cls.model_validate_bytes(b"data:\n  k: 1\n  k: 2\n", "yaml"),
        ):
            assert res.data == {"k": 1}

    for cls in (FieldBeforeLast, FieldWrapLast):
        for fn in (
            lambda c=cls: c.model_validate_bytes(
                b'{"data": {"k": 1, "k": 2}}', "json", options={"duplicates": "refuse"}
            ),
            lambda c=cls: c.model_validate_bytes(
                b"data:\n  k: 1\n  k: 2\n", "yaml", options={"duplicates": "refuse"}
            ),
        ):
            hook_seen.clear()
            with pytest.raises(SturyValidationError) as exc_fl_ref:
                fn()
            errs = exc_fl_ref.value.errors()
            assert len(errs) == 1
            assert tuple(errs[0]["loc"]) == ("data", "k")
            assert errs[0]["type"] == "duplicate_key"
            assert hook_seen == []

        for res in (
            cls.model_validate_bytes(
                b'{"data": {"k": 1, "k": 2}}', "json", options={"duplicates": "first"}
            ),
            cls.model_validate_bytes(
                b"data:\n  k: 1\n  k: 2\n", "yaml", options={"duplicates": "first"}
            ),
        ):
            assert res.data == {"k": 1}

    # 3. iter_validate on an empty RecordBatchStream rejects options={"duplicates": "all"}.
    class StreamRow(Model):
        x: int

    empty_stream = stury.query_arrow(b"x\n1\n", "SELECT x FROM input WHERE x < 0", format="csv")
    assert isinstance(empty_stream, stury.RecordBatchStream)
    with pytest.raises(stury.SturyUnsupportedError, match="duplicates='all'"):
        list(StreamRow.iter_validate(empty_stream, options={"duplicates": "all"}))

    empty_stream_ok = stury.query_arrow(
        b"x\n1\n", "SELECT x FROM input WHERE x < 0", format="csv"
    )
    assert list(StreamRow.iter_validate(empty_stream_ok, options={"duplicates": "first"})) == []

    # 4. Container-valued ListEnum / DictEnum (incl. _missing_ fatal errors and duplicate keys)
    #    have full DemandSink JSON path (validate_json) vs TreeTape/CapturedVal path (validate_bytes/validate_python) parity.
    class ListEnum(enum.Enum):
        PAIR = [1, 2]

        @classmethod
        def _missing_(cls, value: object) -> Any:
            if value == [9, 9]:
                raise stury.SturyLimitError("list enum exploded")
            return None

    class DictEnum(enum.Enum):
        FIRST = {"k": 1}
        SECOND = {"k": 2}

        @classmethod
        def _missing_(cls, value: object) -> Any:
            if value == {"boom": 1}:
                raise stury.SturyLimitError("dict enum exploded")
            return None

    ta_list_enum = TypeAdapter(ListEnum)
    assert ta_list_enum.validate_python([1, 2]) is ListEnum.PAIR
    assert ta_list_enum.validate_json(b"[1, 2]") is ListEnum.PAIR
    assert ta_list_enum.validate_bytes(b"- 1\n- 2\n", "yaml") is ListEnum.PAIR

    for fn in (
        lambda: ta_list_enum.validate_python([3, 4]),
        lambda: ta_list_enum.validate_json(b"[3, 4]"),
        lambda: ta_list_enum.validate_bytes(b"- 3\n- 4\n", "yaml"),
    ):
        with pytest.raises(SturyValidationError) as exc_le:
            fn()
        assert [e["type"] for e in exc_le.value.errors()] == ["enum"]

    for fn in (
        lambda: ta_list_enum.validate_python([9, 9]),
        lambda: ta_list_enum.validate_json(b"[9, 9]"),
        lambda: ta_list_enum.validate_bytes(b"- 9\n- 9\n", "yaml"),
    ):
        with pytest.raises(stury.SturyLimitError, match="list enum exploded"):
            fn()

    class ContainerEnumBox(Model):
        pair: ListEnum
        pairs: list[ListEnum] = Field(default_factory=list)
        by_name: dict[str, ListEnum] = Field(default_factory=dict)

    for res in (
        ContainerEnumBox.model_validate(
            {"pair": [1, 2], "pairs": [[1, 2]], "by_name": {"p": [1, 2]}}
        ),
        ContainerEnumBox.model_validate_json(
            b'{"pair": [1, 2], "pairs": [[1, 2]], "by_name": {"p": [1, 2]}}'
        ),
        ContainerEnumBox.model_validate_bytes(
            b"pair:\n  - 1\n  - 2\npairs:\n  - [1, 2]\nby_name:\n  p: [1, 2]\n",
            "yaml",
        ),
    ):
        assert res.pair is ListEnum.PAIR
        assert res.pairs == [ListEnum.PAIR]
        assert res.by_name == {"p": ListEnum.PAIR}

    for fn in (
        lambda: ContainerEnumBox.model_validate({"pair": [9, 9]}),
        lambda: ContainerEnumBox.model_validate_json(b'{"pair": [9, 9]}'),
        lambda: ContainerEnumBox.model_validate_bytes(b"pair:\n  - 9\n  - 9\n", "yaml"),
    ):
        with pytest.raises(stury.SturyLimitError, match="list enum exploded"):
            fn()

    ta_dict_enum = TypeAdapter(DictEnum)
    assert ta_dict_enum.validate_python({"k": 1}) is DictEnum.FIRST
    assert ta_dict_enum.validate_json(b'{"k": 1}') is DictEnum.FIRST
    assert ta_dict_enum.validate_bytes(b"k: 1\n", "yaml") is DictEnum.FIRST

    for fn in (
        lambda: ta_dict_enum.validate_python({"boom": 1}),
        lambda: ta_dict_enum.validate_json(b'{"boom": 1}'),
        lambda: ta_dict_enum.validate_bytes(b"boom: 1\n", "yaml"),
    ):
        with pytest.raises(stury.SturyLimitError, match="dict enum exploded"):
            fn()

    for fn in (
        lambda: ta_dict_enum.validate_bytes(
            b'{"k": 1, "k": 2}', "json", options={"duplicates": "refuse"}
        ),
        lambda: ta_dict_enum.validate_bytes(
            b"k: 1\nk: 2\n", "yaml", options={"duplicates": "refuse"}
        ),
    ):
        with pytest.raises(SturyValidationError) as exc_de_ref:
            fn()
        errs = exc_de_ref.value.errors()
        assert len(errs) == 1
        assert tuple(errs[0]["loc"]) == ("k",)
        assert errs[0]["type"] == "duplicate_key"

    assert (
        ta_dict_enum.validate_bytes(
            b'{"k": 1, "k": 2}', "json", options={"duplicates": "first"}
        )
        is DictEnum.FIRST
    )
    assert (
        ta_dict_enum.validate_bytes(b"k: 1\nk: 2\n", "yaml", options={"duplicates": "first"})
        is DictEnum.FIRST
    )
    assert (
        ta_dict_enum.validate_bytes(
            b'{"k": 1, "k": 2}', "json", options={"duplicates": "last"}
        )
        is DictEnum.SECOND
    )
    assert (
        ta_dict_enum.validate_bytes(b"k: 1\nk: 2\n", "yaml", options={"duplicates": "last"})
        is DictEnum.SECOND
    )

    class DictEnumModelRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        d: DictEnum

    class DictEnumModelFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        d: DictEnum

    for fn in (
        lambda: DictEnumModelRefuse.model_validate_json(b'{"d": {"k": 1, "k": 2}}'),
        lambda: DictEnumModelRefuse.model_validate_bytes(b"d:\n  k: 1\n  k: 2\n", "yaml"),
    ):
        with pytest.raises(SturyValidationError) as exc_dm_ref:
            fn()
        errs = exc_dm_ref.value.errors()
        assert len(errs) == 1
        assert tuple(errs[0]["loc"]) == ("d", "k")
        assert errs[0]["type"] == "duplicate_key"

    assert DictEnumModelFirst.model_validate_json(b'{"d": {"k": 1, "k": 2}}').d is DictEnum.FIRST
    assert (
        DictEnumModelFirst.model_validate_bytes(b"d:\n  k: 1\n  k: 2\n", "yaml").d
        is DictEnum.FIRST
    )


def test_fixed_tuple_constraints_enum_deferral_dataclass_init_false_and_plain_dup() -> None:
    # 1. Fixed-length tuple[int, int] ignores min_length/max_length across Python/JSON/YAML
    #    (matching validate_tuple), while still enforcing exact tuple_length; variadic tuples
    #    continue enforcing min_length/max_length.
    class FixedTupleConstraints(Model):
        pair_min: tuple[int, int] = Field(min_length=3)
        pair_max: tuple[int, int] = Field(max_length=1)

    for res in (
        FixedTupleConstraints.model_validate({"pair_min": (1, 2), "pair_max": (3, 4)}),
        FixedTupleConstraints.model_validate_json(b'{"pair_min": [1, 2], "pair_max": [3, 4]}'),
        FixedTupleConstraints.model_validate_bytes(
            b"pair_min:\n  - 1\n  - 2\npair_max:\n  - 3\n  - 4\n", "yaml"
        ),
    ):
        assert res.pair_min == (1, 2)
        assert res.pair_max == (3, 4)

    fixed_schema = FixedTupleConstraints.model_json_schema()
    for prop_name in ("pair_min", "pair_max"):
        prop = fixed_schema["properties"][prop_name]
        assert prop["minItems"] == 2
        assert prop["maxItems"] == 2
        assert len(prop["prefixItems"]) == 2

    for fn in (
        lambda: FixedTupleConstraints.model_validate({"pair_min": (1,), "pair_max": (3, 4, 5)}),
        lambda: FixedTupleConstraints.model_validate_json(
            b'{"pair_min": [1], "pair_max": [3, 4, 5]}'
        ),
        lambda: FixedTupleConstraints.model_validate_bytes(
            b"pair_min:\n  - 1\npair_max:\n  - 3\n  - 4\n  - 5\n", "yaml"
        ),
    ):
        with pytest.raises(SturyValidationError) as exc_ft:
            fn()
        errs = exc_ft.value.errors()
        assert [(tuple(e["loc"]), e["type"]) for e in errs] == [
            (("pair_min",), "tuple_length"),
            (("pair_max",), "tuple_length"),
        ]

    class VariadicTupleConstraints(Model):
        items: tuple[int, ...] = Field(min_length=3)

    assert VariadicTupleConstraints.model_json_schema()["properties"]["items"]["minItems"] == 3

    for fn in (
        lambda: VariadicTupleConstraints.model_validate({"items": (1, 2)}),
        lambda: VariadicTupleConstraints.model_validate_json(b'{"items": [1, 2]}'),
        lambda: VariadicTupleConstraints.model_validate_bytes(
            b"items:\n  - 1\n  - 2\n", "yaml"
        ),
    ):
        with pytest.raises(SturyValidationError) as exc_vt:
            fn()
        errs = exc_vt.value.errors()
        assert [(tuple(e["loc"]), e["type"]) for e in errs] == [(("items",), "too_short")]

    # 2. PlanNode::Enum hook reachability: overwritten duplicate_keys="last" entries in
    #    dict[str, DictEnum] and scalar-then-container Model fields must not eagerly fire
    #    _missing_ across the DemandSink JSON path and TreeTape/CapturedVal path (YAML); plus AliasChoices / AliasPath
    #    with duplicate_keys="refuse" | "first" | "last".
    missing_calls: list[Any] = []

    class DictEnum(enum.Enum):
        FIRST = {"k": 1}
        SECOND = {"k": 2}

        @classmethod
        def _missing_(cls, value: object) -> Any:
            missing_calls.append(value)
            if value in ({"boom": 1}, "boom"):
                raise stury.SturyLimitError("dict enum exploded")
            return None

    ta_dict_map = TypeAdapter(dict[str, DictEnum])
    for fn in (
        lambda: ta_dict_map.validate_json(b'{"a": {"boom": 1}, "a": {"k": 1}}'),
        lambda: ta_dict_map.validate_bytes(b"a:\n  boom: 1\na:\n  k: 1\n", "yaml"),
        lambda: ta_dict_map.validate_json(b'{"a": "boom", "a": {"k": 1}}'),
        lambda: ta_dict_map.validate_bytes(b"a: boom\na:\n  k: 1\n", "yaml"),
    ):
        missing_calls.clear()
        assert fn() == {"a": DictEnum.FIRST}
        assert missing_calls == []

    for fn in (
        lambda: ta_dict_map.validate_json(b'{"a": {"k": 1}, "a": {"boom": 1}}'),
        lambda: ta_dict_map.validate_bytes(b"a:\n  k: 1\na:\n  boom: 1\n", "yaml"),
    ):
        missing_calls.clear()
        with pytest.raises(stury.SturyLimitError, match="dict enum exploded"):
            fn()
        assert missing_calls == [{"boom": 1}]

    class DictEnumFieldLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        d: DictEnum
        m: dict[str, DictEnum] = Field(default_factory=dict)

    for fn in (
        lambda: DictEnumFieldLast.model_validate_json(
            b'{"d": "boom", "d": {"k": 1}, "m": {"x": "boom", "x": {"k": 2}}}'
        ),
        lambda: DictEnumFieldLast.model_validate_bytes(
            b"d: boom\nd:\n  k: 1\nm:\n  x: boom\n  x:\n    k: 2\n", "yaml"
        ),
        lambda: DictEnumFieldLast.model_validate_json(
            b'{"d": {"boom": 1}, "d": {"k": 1}, "m": {"x": {"boom": 1}, "x": {"k": 2}}}'
        ),
        lambda: DictEnumFieldLast.model_validate_bytes(
            b"d:\n  boom: 1\nd:\n  k: 1\nm:\n  x:\n    boom: 1\n  x:\n    k: 2\n", "yaml"
        ),
    ):
        missing_calls.clear()
        res = fn()
        assert res.d is DictEnum.FIRST
        assert res.m == {"x": DictEnum.SECOND}
        assert missing_calls == []

    class DictEnumAliasChoicesLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        d: DictEnum = Field(validation_alias=AliasChoices("primary", "fallback"))

    class DictEnumAliasChoicesFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        d: DictEnum = Field(validation_alias=AliasChoices("primary", "fallback"))

    class DictEnumAliasChoicesRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        d: DictEnum = Field(validation_alias=AliasChoices("primary", "fallback"))

    for cls in (DictEnumAliasChoicesLast, DictEnumAliasChoicesFirst):
        for fn in (
            lambda c=cls: c.model_validate_json(
                b'{"fallback": {"boom": 1}, "primary": {"k": 1}}'
            ),
            lambda c=cls: c.model_validate_bytes(
                b"fallback:\n  boom: 1\nprimary:\n  k: 1\n", "yaml"
            ),
            lambda c=cls: c.model_validate_json(b'{"fallback": "boom", "primary": {"k": 1}}'),
            lambda c=cls: c.model_validate_bytes(
                b"fallback: boom\nprimary:\n  k: 1\n", "yaml"
            ),
        ):
            missing_calls.clear()
            assert fn().d is DictEnum.FIRST
            assert missing_calls == []

    for res in (
        DictEnumAliasChoicesLast.model_validate_json(
            b'{"primary": {"boom": 1}, "primary": {"k": 2}}'
        ),
        DictEnumAliasChoicesLast.model_validate_bytes(
            b"primary:\n  boom: 1\nprimary:\n  k: 2\n", "yaml"
        ),
    ):
        assert res.d is DictEnum.SECOND

    for res in (
        DictEnumAliasChoicesFirst.model_validate_json(
            b'{"primary": {"k": 1}, "primary": {"boom": 1}}'
        ),
        DictEnumAliasChoicesFirst.model_validate_bytes(
            b"primary:\n  k: 1\nprimary:\n  boom: 1\n", "yaml"
        ),
    ):
        assert res.d is DictEnum.FIRST

    for fn in (
        lambda: DictEnumAliasChoicesRefuse.model_validate_json(
            b'{"primary": {"k": 1}, "primary": {"k": 2}}'
        ),
        lambda: DictEnumAliasChoicesRefuse.model_validate_bytes(
            b"primary:\n  k: 1\nprimary:\n  k: 2\n", "yaml"
        ),
        lambda: DictEnumAliasChoicesRefuse.model_validate_json(
            b'{"primary": {"k": 1, "k": 2}}'
        ),
        lambda: DictEnumAliasChoicesRefuse.model_validate_bytes(
            b"primary:\n  k: 1\n  k: 2\n", "yaml"
        ),
    ):
        with pytest.raises(SturyValidationError) as exc_ac_ref:
            fn()
        assert any(e["type"] == "duplicate_key" for e in exc_ac_ref.value.errors())

    class DictEnumAliasPathLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        d: DictEnum = Field(validation_alias=AliasPath("meta", "d"))

    class DictEnumAliasPathFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        d: DictEnum = Field(validation_alias=AliasPath("meta", "d"))

    class DictEnumAliasPathRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        d: DictEnum = Field(validation_alias=AliasPath("meta", "d"))

    for res in (
        DictEnumAliasPathLast.model_validate_json(
            b'{"meta": {"d": {"boom": 1}}, "meta": {"d": {"k": 2}}}'
        ),
        DictEnumAliasPathLast.model_validate_bytes(
            b"meta:\n  d:\n    boom: 1\nmeta:\n  d:\n    k: 2\n", "yaml"
        ),
        DictEnumAliasPathLast.model_validate_json(b'{"meta": {"d": {"k": 1, "k": 2}}}'),
        DictEnumAliasPathLast.model_validate_bytes(
            b"meta:\n  d:\n    k: 1\n    k: 2\n", "yaml"
        ),
    ):
        assert res.d is DictEnum.SECOND

    for res in (
        DictEnumAliasPathFirst.model_validate_json(
            b'{"meta": {"d": {"k": 1}}, "meta": {"d": {"boom": 1}}}'
        ),
        DictEnumAliasPathFirst.model_validate_bytes(
            b"meta:\n  d:\n    k: 1\nmeta:\n  d:\n    boom: 1\n", "yaml"
        ),
        DictEnumAliasPathFirst.model_validate_json(b'{"meta": {"d": {"k": 1, "k": 2}}}'),
        DictEnumAliasPathFirst.model_validate_bytes(
            b"meta:\n  d:\n    k: 1\n    k: 2\n", "yaml"
        ),
    ):
        assert res.d is DictEnum.FIRST

    for fn in (
        lambda: DictEnumAliasPathRefuse.model_validate_json(
            b'{"meta": {"d": {"k": 1}}, "meta": {"d": {"k": 2}}}'
        ),
        lambda: DictEnumAliasPathRefuse.model_validate_bytes(
            b"meta:\n  d:\n    k: 1\nmeta:\n  d:\n    k: 2\n", "yaml"
        ),
        lambda: DictEnumAliasPathRefuse.model_validate_json(b'{"meta": {"d": {"k": 1, "k": 2}}}'),
        lambda: DictEnumAliasPathRefuse.model_validate_bytes(
            b"meta:\n  d:\n    k: 1\n    k: 2\n", "yaml"
        ),
    ):
        with pytest.raises(SturyValidationError) as exc_ap_ref:
            fn()
        assert any(e["type"] == "duplicate_key" for e in exc_ap_ref.value.errors())

    # 3. @dataclass with field(init=False) initialized in __post_init__.
    @dataclasses.dataclass
    class ComputedDC:
        x: int
        doubled: int = dataclasses.field(init=False)
        tag: str = dataclasses.field(init=False, default="init")

        def __post_init__(self) -> None:
            self.doubled = self.x * 2
            self.tag = f"x={self.x}"

    ta_dc = TypeAdapter(ComputedDC)
    for res in (
        ta_dc.validate_python({"x": 7}),
        ta_dc.validate_json(b'{"x": 7}'),
        ta_dc.validate_bytes(b"x: 7\n", "yaml"),
        ta_dc.validate_json(b'{"x": 7, "doubled": 999}'),
    ):
        assert isinstance(res, ComputedDC)
        assert res.x == 7
        assert res.doubled == 14
        assert res.tag == "x=7"

    class ModelWithComputedDC(Model):
        dc: ComputedDC

    for res in (
        ModelWithComputedDC.model_validate({"dc": {"x": 5}}),
        ModelWithComputedDC.model_validate_json(b'{"dc": {"x": 5}}'),
        ModelWithComputedDC.model_validate_bytes(b"dc:\n  x: 5\n", "yaml"),
    ):
        assert isinstance(res.dc, ComputedDC)
        assert res.dc.x == 5
        assert res.dc.doubled == 10
        assert res.dc.tag == "x=5"

    # 4. @model_validator(mode="plain") and @field_validator(..., mode="plain")
    #    with duplicate_keys="refuse" | "first" (and options={"duplicates": ...}).
    plain_seen: list[Any] = []

    class ModelPlainRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        a: int

        @model_validator(mode="plain")
        @classmethod
        def _plain(cls, v: Any) -> Any:
            plain_seen.append(v)
            return v

    class ModelPlainFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        a: int

        @model_validator(mode="plain")
        @classmethod
        def _plain(cls, v: Any) -> Any:
            plain_seen.append(v)
            return v

    for fn in (
        lambda: ModelPlainRefuse.model_validate_json(b'{"a": 1, "a": 2}'),
        lambda: ModelPlainRefuse.model_validate_bytes(b"a: 1\na: 2\n", "yaml"),
    ):
        plain_seen.clear()
        with pytest.raises(SturyValidationError) as exc_mp_ref:
            fn()
        errs = exc_mp_ref.value.errors()
        assert len(errs) == 1
        assert tuple(errs[0]["loc"]) == ("a",)
        assert errs[0]["type"] == "duplicate_key"
        assert plain_seen == []

    for fn in (
        lambda: ModelPlainFirst.model_validate_json(b'{"a": 1, "a": 2}'),
        lambda: ModelPlainFirst.model_validate_bytes(b"a: 1\na: 2\n", "yaml"),
    ):
        plain_seen.clear()
        assert fn() == {"a": 1}
        assert plain_seen == [{"a": 1}]

    class FieldPlainRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        data: dict[str, int]

        @field_validator("data", mode="plain")
        @classmethod
        def _plain(cls, v: Any) -> Any:
            plain_seen.append(v)
            return v

    class FieldPlainFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        data: dict[str, int]

        @field_validator("data", mode="plain")
        @classmethod
        def _plain(cls, v: Any) -> Any:
            plain_seen.append(v)
            return v

    for fn in (
        lambda: FieldPlainRefuse.model_validate_json(b'{"data": {"k": 1, "k": 2}}'),
        lambda: FieldPlainRefuse.model_validate_bytes(b"data:\n  k: 1\n  k: 2\n", "yaml"),
    ):
        plain_seen.clear()
        with pytest.raises(SturyValidationError) as exc_fp_ref:
            fn()
        errs = exc_fp_ref.value.errors()
        assert len(errs) == 1
        assert tuple(errs[0]["loc"]) == ("data", "k")
        assert errs[0]["type"] == "duplicate_key"
        assert plain_seen == []

    for fn in (
        lambda: FieldPlainFirst.model_validate_json(b'{"data": {"k": 1, "k": 2}}'),
        lambda: FieldPlainFirst.model_validate_bytes(b"data:\n  k: 1\n  k: 2\n", "yaml"),
    ):
        plain_seen.clear()
        res = fn()
        assert res.data == {"k": 1}
        assert plain_seen == [{"k": 1}]

    class ModelPlainLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        a: int

        @model_validator(mode="plain")
        @classmethod
        def _plain(cls, v: Any) -> Any:
            plain_seen.append(v)
            return v

    class FieldPlainLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        data: dict[str, int]

        @field_validator("data", mode="plain")
        @classmethod
        def _plain(cls, v: Any) -> Any:
            plain_seen.append(v)
            return v

    for fn in (
        lambda: ModelPlainLast.model_validate_bytes(
            b'{"a": 1, "a": 2}', "json", options={"duplicates": "refuse"}
        ),
        lambda: ModelPlainLast.model_validate_bytes(
            b"a: 1\na: 2\n", "yaml", options={"duplicates": "refuse"}
        ),
    ):
        plain_seen.clear()
        with pytest.raises(SturyValidationError) as exc_mpl_ref:
            fn()
        errs = exc_mpl_ref.value.errors()
        assert len(errs) == 1
        assert tuple(errs[0]["loc"]) == ("a",)
        assert errs[0]["type"] == "duplicate_key"
        assert plain_seen == []

    for fn in (
        lambda: ModelPlainLast.model_validate_bytes(
            b'{"a": 1, "a": 2}', "json", options={"duplicates": "first"}
        ),
        lambda: ModelPlainLast.model_validate_bytes(
            b"a: 1\na: 2\n", "yaml", options={"duplicates": "first"}
        ),
    ):
        plain_seen.clear()
        assert fn() == {"a": 1}
        assert plain_seen == [{"a": 1}]

    for fn in (
        lambda: FieldPlainLast.model_validate_bytes(
            b'{"data": {"k": 1, "k": 2}}', "json", options={"duplicates": "refuse"}
        ),
        lambda: FieldPlainLast.model_validate_bytes(
            b"data:\n  k: 1\n  k: 2\n", "yaml", options={"duplicates": "refuse"}
        ),
    ):
        plain_seen.clear()
        with pytest.raises(SturyValidationError) as exc_fpl_ref:
            fn()
        errs = exc_fpl_ref.value.errors()
        assert len(errs) == 1
        assert tuple(errs[0]["loc"]) == ("data", "k")
        assert errs[0]["type"] == "duplicate_key"
        assert plain_seen == []

    for fn in (
        lambda: FieldPlainLast.model_validate_bytes(
            b'{"data": {"k": 1, "k": 2}}', "json", options={"duplicates": "first"}
        ),
        lambda: FieldPlainLast.model_validate_bytes(
            b"data:\n  k: 1\n  k: 2\n", "yaml", options={"duplicates": "first"}
        ),
    ):
        plain_seen.clear()
        res = fn()
        assert res.data == {"k": 1}
        assert plain_seen == [{"k": 1}]


def test_local_hint_cache_batch_depth_and_exclude_none_enum_json() -> None:
    import json
    import sys
    import types

    import pyarrow as pa

    # 1. Function-local Models under `from __future__ import annotations` cache resolved hints on
    #    the class so `TypeAdapter` and other functions' models/subclasses still resolve them.
    mod_name = "_stury_test_cached_local_hints_mod"
    fake_mod = types.ModuleType(mod_name)
    sys.modules[mod_name] = fake_mod
    try:
        code = (
            "from __future__ import annotations\n"
            "import dataclasses\n"
            "from datetime import date\n"
            "from typing import Annotated, Literal, TypedDict, Union\n"
            "from stury import Field, Model, TypeAdapter\n"
            "\n"
            "class ModChild(Model):\n"
            "    d: date\n"
            "\n"
            "def make_models():\n"
            "    class Inner(Model):\n"
            "        x: int\n"
            "    class Outer(Model):\n"
            "        inner: Inner\n"
            "    return Inner, Outer\n"
            "\n"
            "def embed_in_other_fn(Outer):\n"
            "    class Inner(Model):\n"
            "        y: str\n"
            "    class Wrapper(Model):\n"
            "        outer: Outer\n"
            "        other: Inner\n"
            "    return Wrapper, Inner\n"
            "\n"
            "def subclass_in_other_fn(Outer):\n"
            "    class Inner(Model):\n"
            "        y: str\n"
            "    class Sub(Outer):\n"
            "        other: Inner\n"
            "    return Sub, Inner\n"
            "\n"
            "def make_local_disc():\n"
            "    CatTag = Literal['cat']\n"
            "    DogTag = Literal['dog']\n"
            "    class Whiskers(Model):\n"
            "        count: int\n"
            "    class Cat(Model):\n"
            "        kind: CatTag\n"
            "        whiskers: Whiskers\n"
            "    class Dog(Model):\n"
            "        kind: DogTag\n"
            "        bark: bool\n"
            "    return Cat, Dog, Whiskers\n"
            "\n"
            "def make_rebuilt():\n"
            "    class A(Model):\n"
            "        b: B\n"
            "    class B(Model):\n"
            "        n: int\n"
            "    A.model_rebuild()\n"
            "    return A, B\n"
            "\n"
            "def make_local_dc_and_td_adapters():\n"
            "    @dataclasses.dataclass\n"
            "    class InnerDC:\n"
            "        x: int\n"
            "    @dataclasses.dataclass\n"
            "    class OuterDC:\n"
            "        inner: InnerDC\n"
            "    class InnerTD(TypedDict):\n"
            "        x: int\n"
            "    class OuterTD(TypedDict):\n"
            "        inner: InnerTD\n"
            "    date = 'shadowed'\n"
            "    return (\n"
            "        TypeAdapter(list[OuterDC]),\n"
            "        InnerDC,\n"
            "        OuterDC,\n"
            "        TypeAdapter(list[OuterTD]),\n"
            "        TypeAdapter(ModChild),\n"
            "    )\n"
        )
        exec(code, fake_mod.__dict__)

        Inner, Outer = fake_mod.make_models()
        ta_outer_list = TypeAdapter(list[Outer])
        with pytest.raises(SturyValidationError):
            ta_outer_list.validate_python([{"inner": {"x": "bad"}}])
        with pytest.raises(SturyValidationError):
            ta_outer_list.validate_json(b'[{"inner": {"x": "bad"}}]')
        assert ta_outer_list.validate_python([{"inner": {"x": 1}}]) == [Outer(inner=Inner(x=1))]

        Wrapper, OtherInner = fake_mod.embed_in_other_fn(Outer)
        wrapped = Wrapper.model_validate({"outer": {"inner": {"x": 7}}, "other": {"y": "ok"}})
        assert isinstance(wrapped.outer.inner, Inner) and wrapped.outer.inner.x == 7
        assert isinstance(wrapped.other, OtherInner) and wrapped.other.y == "ok"
        with pytest.raises(SturyValidationError):
            Wrapper.model_validate({"outer": {"inner": {"x": "bad"}}, "other": {"y": "ok"}})
        with pytest.raises(SturyValidationError):
            Wrapper.model_validate({"outer": {"inner": {"x": 7}}, "other": {"y": 123}})

        Sub, SubInner = fake_mod.subclass_in_other_fn(Outer)
        sub_val = Sub.model_validate({"inner": {"x": 9}, "other": {"y": "hi"}})
        assert isinstance(sub_val.inner, Inner) and sub_val.inner.x == 9
        assert isinstance(sub_val.other, SubInner) and sub_val.other.y == "hi"
        with pytest.raises(SturyValidationError):
            Sub.model_validate({"inner": {"x": "bad"}, "other": {"y": "hi"}})

        Cat, Dog, Whiskers = fake_mod.make_local_disc()
        ta_pet = TypeAdapter(Annotated[Union[Cat, Dog], Field(discriminator="kind")])
        cat = ta_pet.validate_python({"kind": "cat", "whiskers": {"count": 12}})
        assert isinstance(cat, Cat) and isinstance(cat.whiskers, Whiskers) and cat.whiskers.count == 12
        with pytest.raises(SturyValidationError):
            ta_pet.validate_python({"kind": "cat", "whiskers": {"count": "bad"}})

        A, B = fake_mod.make_rebuilt()
        ta_a = TypeAdapter(list[A])
        assert ta_a.validate_python([{"b": {"n": 42}}]) == [A(b=B(n=42))]
        with pytest.raises(SturyValidationError):
            ta_a.validate_python([{"b": {"n": "nope"}}])

        ta_dc, InnerDC, OuterDC, ta_td, ta_mod_child = fake_mod.make_local_dc_and_td_adapters()
        assert ta_dc.validate_python([{"inner": {"x": 3}}]) == [OuterDC(inner=InnerDC(x=3))]
        with pytest.raises(SturyValidationError):
            ta_dc.validate_python([{"inner": {"x": "bad"}}])
        assert ta_td.validate_python([{"inner": {"x": 4}}]) == [{"inner": {"x": 4}}]
        with pytest.raises(SturyValidationError):
            ta_td.validate_python([{"inner": {"x": "bad"}}])
        mc = ta_mod_child.validate_python({"d": "2026-02-01"})
        assert mc.d == datetime.date(2026, 2, 1)
    finally:
        sys.modules.pop(mod_name, None)

    # 2. VectorBatch/Arrow path (`batch.rs::scalar_to_captured`) propagates nesting depth across nested
    #    List/Struct columns and into Variant values, enforcing MAX_MODEL_DEPTH = 512.
    def _encode_nested_variant_arrays(levels: int) -> bytes:
        # Parquet Variant v1: empty array `[]` (basic_type=3, off_size=1, count=0, offsets=[0]).
        buf = b"\x03\x00\x00"
        for _ in range(levels - 1):
            n = len(buf)
            if n <= 0xFF:
                buf = bytes([0x03, 1, 0, n]) + buf
            elif n <= 0xFFFF:
                buf = bytes([0x07, 1]) + (0).to_bytes(2, "little") + n.to_bytes(2, "little") + buf
            else:
                buf = bytes([0x0F, 1]) + (0).to_bytes(4, "little") + n.to_bytes(4, "little") + buf
        return buf

    def _build_nested_variant_batch(wrapper_levels: int, variant_arrays: int) -> pa.RecordBatch:
        var_fields = [
            pa.field("metadata", pa.binary(), nullable=False),
            pa.field("value", pa.binary(), nullable=False),
        ]
        arr: pa.Array = pa.StructArray.from_arrays(
            [
                pa.array([b"\x01\x00\x00"], type=pa.binary()),
                pa.array([_encode_nested_variant_arrays(variant_arrays)], type=pa.binary()),
            ],
            fields=var_fields,
        )
        field = pa.field(
            "inner",
            arr.type,
            metadata={b"ARROW:extension:name": b"arrow.parquet.variant"},
        )
        for i in range(wrapper_levels):
            if i % 2 == 0:
                arr = pa.StructArray.from_arrays([arr], fields=[field])
            else:
                arr = pa.ListArray.from_arrays(
                    pa.array([0, 1], type=pa.int32()),
                    arr,
                    type=pa.list_(field),
                )
            field = pa.field("inner", arr.type)
        return pa.RecordBatch.from_arrays([arr], names=["payload"])

    class DeepRow(Model):
        payload: Any

    class EmptyRow(Model):
        pass

    # Row(0) + 10 List/Struct wrappers + 502 Variant arrays => innermost `[]` at depth 512 (allowed).
    rb_ok = _build_nested_variant_batch(10, 502)
    ok_rows = DeepRow.model_validate_many(rb_ok)
    assert len(ok_rows) == 1
    # Verify the Variant actually decoded (not raw bytes fallback) all the way to the innermost `[]`.
    cur: Any = ok_rows[0].payload
    depth_walked = 0
    while isinstance(cur, (dict, list)):
        depth_walked += 1
        if isinstance(cur, dict):
            cur = cur["inner"]
        elif cur:
            cur = cur[0]
        else:
            break
    assert depth_walked == 512
    assert len(EmptyRow.model_validate_many(rb_ok)) == 1

    # Row(0) + 10 List/Struct wrappers + 503 Variant arrays => innermost `[]` at depth 513 (rejected).
    rb_over = _build_nested_variant_batch(10, 503)
    with pytest.raises(stury.SturyLimitError):
        DeepRow.model_validate_many(rb_over)
    # Even when `payload` is ignored by the model, `decode_cell` / `scalar_to_captured` enforces depth.
    with pytest.raises(stury.SturyLimitError):
        EmptyRow.model_validate_many(rb_over)

    # 3. `model_dump_json(exclude_none=True)` matches `model_dump(mode="json", exclude_none=True)`
    #    on None-valued Enums and child `@model_serializer`s returning None (without double calls).
    class E(enum.Enum):
        EMPTY = None
        VAL = "ok"

    class NestedE(enum.Enum):
        WRAP_EMPTY = E.EMPTY

    child_val_calls: list[int] = []

    class ChildNone(Model):
        x: int = 1

        @model_serializer(mode="plain")
        def _ser(self) -> Any:
            return None

    class ChildVal(Model):
        x: int = 1

        @model_serializer(mode="plain")
        def _ser(self) -> Any:
            child_val_calls.append(1)
            return {"k": self.x}

    class DumpHost(Model):
        model_config: ConfigDict = {"extra": "allow"}
        e_empty: E = E.EMPTY
        e_nested: NestedE = NestedE.WRAP_EMPTY
        e_kept: E = E.VAL
        child_none: ChildNone = Field(default_factory=ChildNone)
        child_val: ChildVal = Field(default_factory=ChildVal)

        @computed_field
        def comp_enum(self) -> E:
            return E.EMPTY

        @computed_field
        def comp_child_none(self) -> ChildNone:
            return ChildNone()

    host = DumpHost(extra_enum=E.EMPTY, extra_child=ChildNone(), extra_kept=E.VAL)
    expected_excl = {"e_kept": "ok", "child_val": {"k": 1}, "extra_kept": "ok"}

    child_val_calls.clear()
    dumped_py = host.model_dump(mode="json", exclude_none=True)
    assert dumped_py == expected_excl
    assert child_val_calls == [1]

    child_val_calls.clear()
    dumped_json = json.loads(host.model_dump_json(exclude_none=True))
    assert dumped_json == expected_excl
    assert child_val_calls == [1]

    dumped_json_all = json.loads(host.model_dump_json(exclude_none=False))
    assert dumped_json_all == {
        "e_empty": None,
        "e_nested": None,
        "e_kept": "ok",
        "child_none": None,
        "child_val": {"k": 1},
        "comp_enum": None,
        "comp_child_none": None,
        "extra_enum": None,
        "extra_child": None,
        "extra_kept": "ok",
    }


def test_shadowed_local_models_cross_module_bases_and_rebuilt_grandchild() -> None:
    import sys
    import types

    mod_a_name = "_stury_shadow_local_mod_a"
    mod_b_name = "_stury_shadow_local_mod_b"
    mod_a = types.ModuleType(mod_a_name)
    mod_b = types.ModuleType(mod_b_name)
    sys.modules[mod_a_name] = mod_a
    sys.modules[mod_b_name] = mod_b
    try:
        code_a = (
            "from __future__ import annotations\n"
            "from typing import Generic, TypeVar\n"
            "from stury import Model, TypeAdapter\n"
            "\n"
            "T = TypeVar('T')\n"
            "\n"
            "class Payload(Model):\n"
            "    v: str\n"
            "\n"
            "class Target(Model):\n"
            "    kind: str\n"
            "\n"
            "class Tag(Model):\n"
            "    code: int\n"
            "\n"
            "class CrossBase(Model):\n"
            "    tag: Tag\n"
            "\n"
            "def make_shadowed_local():\n"
            "    class Payload(Model):\n"
            "        v: int\n"
            "    class LocalInner(Model):\n"
            "        payload: Payload\n"
            "    class Box(Model, Generic[T]):\n"
            "        item: T\n"
            "        payload: Payload\n"
            "    return LocalInner, Payload, Box\n"
            "\n"
            "def use_in_other_fn(LocalInner, Box):\n"
            "    class Payload(Model):\n"
            "        v: float\n"
            "    class OtherOuter(Model):\n"
            "        inner: LocalInner\n"
            "        own: Payload\n"
            "    class OtherSub(LocalInner):\n"
            "        own: Payload\n"
            "    class OtherArg(Model):\n"
            "        p: Payload\n"
            "    return (\n"
            "        OtherOuter,\n"
            "        OtherSub,\n"
            "        Payload,\n"
            "        OtherArg,\n"
            "        Box[OtherArg],\n"
            "        TypeAdapter(LocalInner),\n"
            "        TypeAdapter(list[LocalInner]),\n"
            "        TypeAdapter(Box[int]),\n"
            "    )\n"
            "\n"
            "def make_rebuilt_chain():\n"
            "    class Base(Model):\n"
            "        t: Target\n"
            "    class Child(Base):\n"
            "        pass\n"
            "    class ChildWithField(Base):\n"
            "        extra: int\n"
            "    class Target(Model):\n"
            "        kind: int\n"
            "    Child.model_rebuild()\n"
            "    ChildWithField.model_rebuild()\n"
            "    return Base, Child, ChildWithField, Target\n"
            "\n"
            "def make_rebuilt_chain_unshadowed():\n"
            "    class Base(Model):\n"
            "        t: OnlyLocalTarget\n"
            "    class Child(Base):\n"
            "        pass\n"
            "    class OnlyLocalTarget(Model):\n"
            "        n: int\n"
            "    Child.model_rebuild()\n"
            "    return Child, OnlyLocalTarget\n"
            "\n"
            "LocalInner, LocalPayload, LocalBox = make_shadowed_local()\n"
            "\n"
            "class ModOuter(Model):\n"
            "    inner: LocalInner\n"
            "    own: Payload\n"
            "\n"
            "class ModSub(LocalInner):\n"
            "    own: Payload\n"
            "\n"
            "IntBox = LocalBox[int]\n"
            "\n"
            "class SubIntBox(IntBox):\n"
            "    own: Payload\n"
            "\n"
            "RebuiltBase, RebuiltChild, RebuiltChildWithField, LocalTarget = make_rebuilt_chain()\n"
            "\n"
            "class GrandChild(RebuiltChild):\n"
            "    pass\n"
            "\n"
            "class GrandChildWithField(RebuiltChildWithField):\n"
            "    pass\n"
            "\n"
            "UnshadowedChild, OnlyLocalTarget = make_rebuilt_chain_unshadowed()\n"
            "\n"
            "class UnshadowedGrandChild(UnshadowedChild):\n"
            "    pass\n"
        )
        exec(code_a, mod_a.__dict__)

        code_b = (
            "from __future__ import annotations\n"
            "from stury import Model\n"
            f"from {mod_a_name} import CrossBase\n"
            "\n"
            "class Tag(Model):\n"
            "    code: str\n"
            "\n"
            "class CrossChild(CrossBase):\n"
            "    own_tag: Tag\n"
        )
        exec(code_b, mod_b.__dict__)

        # 1. Embedding & subclassing at module scope with shadowed module-level `Payload`.
        mo = mod_a.ModOuter.model_validate({"inner": {"payload": {"v": 7}}, "own": {"v": "hi"}})
        assert isinstance(mo.inner.payload, mod_a.LocalPayload) and mo.inner.payload.v == 7
        assert isinstance(mo.own, mod_a.Payload) and mo.own.v == "hi"
        with pytest.raises(SturyValidationError):
            mod_a.ModOuter.model_validate({"inner": {"payload": {"v": "bad"}}, "own": {"v": "hi"}})

        ms = mod_a.ModSub.model_validate({"payload": {"v": 9}, "own": {"v": "ok"}})
        assert isinstance(ms.payload, mod_a.LocalPayload) and ms.payload.v == 9
        assert isinstance(ms.own, mod_a.Payload) and ms.own.v == "ok"
        with pytest.raises(SturyValidationError):
            mod_a.ModSub.model_validate({"payload": {"v": "bad"}, "own": {"v": "ok"}})

        # 2. TypeAdapter(LocalInner) and TypeAdapter(list[LocalInner]) at module scope.
        ta_single = TypeAdapter(mod_a.LocalInner)
        ta_list = TypeAdapter(list[mod_a.LocalInner])
        single = ta_single.validate_python({"payload": {"v": 11}})
        assert isinstance(single.payload, mod_a.LocalPayload) and single.payload.v == 11
        with pytest.raises(SturyValidationError):
            ta_single.validate_python({"payload": {"v": "not-int"}})
        items = ta_list.validate_python([{"payload": {"v": 12}}])
        assert isinstance(items[0].payload, mod_a.LocalPayload) and items[0].payload.v == 12
        with pytest.raises(SturyValidationError):
            ta_list.validate_python([{"payload": {"v": "not-int"}}])

        # 3. Function-local Generic specialization `Box[int]` + subclass + TypeAdapter.
        ib = mod_a.IntBox.model_validate({"item": 5, "payload": {"v": 13}})
        assert ib.item == 5 and isinstance(ib.payload, mod_a.LocalPayload) and ib.payload.v == 13
        with pytest.raises(SturyValidationError):
            mod_a.IntBox.model_validate({"item": 5, "payload": {"v": "bad"}})
        with pytest.raises(SturyValidationError):
            mod_a.IntBox.model_validate({"item": "bad", "payload": {"v": 13}})

        sib = mod_a.SubIntBox.model_validate({"item": 6, "payload": {"v": 14}, "own": {"v": "s"}})
        assert isinstance(sib.payload, mod_a.LocalPayload) and sib.payload.v == 14
        assert isinstance(sib.own, mod_a.Payload) and sib.own.v == "s"

        ta_box_list = TypeAdapter(list[mod_a.IntBox])
        bl = ta_box_list.validate_python([{"item": 1, "payload": {"v": 2}}])
        assert isinstance(bl[0].payload, mod_a.LocalPayload) and bl[0].payload.v == 2
        with pytest.raises(SturyValidationError):
            ta_box_list.validate_python([{"item": 1, "payload": {"v": "bad"}}])

        # 4. Inside another function with its own distinct shadowed `Payload(v: float)`.
        (
            OtherOuter,
            OtherSub,
            OtherPayload,
            OtherArg,
            ArgBox,
            ta_other_single,
            ta_other_list,
            ta_other_box,
        ) = mod_a.use_in_other_fn(mod_a.LocalInner, mod_a.LocalBox)

        oo = OtherOuter.model_validate({"inner": {"payload": {"v": 3}}, "own": {"v": 1.5}})
        assert isinstance(oo.inner.payload, mod_a.LocalPayload) and oo.inner.payload.v == 3
        assert isinstance(oo.own, OtherPayload) and oo.own.v == 1.5
        with pytest.raises(SturyValidationError):
            OtherOuter.model_validate({"inner": {"payload": {"v": "bad"}}, "own": {"v": 1.5}})

        osub = OtherSub.model_validate({"payload": {"v": 4}, "own": {"v": 2.5}})
        assert isinstance(osub.payload, mod_a.LocalPayload) and osub.payload.v == 4
        assert isinstance(osub.own, OtherPayload) and osub.own.v == 2.5

        ab = ArgBox.model_validate({"item": {"p": {"v": 3.5}}, "payload": {"v": 8}})
        assert isinstance(ab.item, OtherArg) and isinstance(ab.item.p, OtherPayload)
        assert isinstance(ab.payload, mod_a.LocalPayload) and ab.payload.v == 8
        with pytest.raises(SturyValidationError):
            ArgBox.model_validate({"item": {"p": {"v": 3.5}}, "payload": {"v": "bad"}})

        assert isinstance(ta_other_single.validate_python({"payload": {"v": 1}}).payload, mod_a.LocalPayload)
        with pytest.raises(SturyValidationError):
            ta_other_single.validate_python({"payload": {"v": "bad"}})
        assert isinstance(ta_other_list.validate_python([{"payload": {"v": 2}}])[0].payload, mod_a.LocalPayload)
        with pytest.raises(SturyValidationError):
            ta_other_list.validate_python([{"payload": {"v": "bad"}}])
        assert isinstance(ta_other_box.validate_python({"item": 9, "payload": {"v": 10}}).payload, mod_a.LocalPayload)
        with pytest.raises(SturyValidationError):
            ta_other_box.validate_python({"item": 9, "payload": {"v": "bad"}})

        # 5. Grandchild subclass of locally rebuilt intermediate models (shadowed and unshadowed).
        gc_val = mod_a.GrandChild.model_validate({"t": {"kind": 42}})
        assert isinstance(gc_val.t, mod_a.LocalTarget) and gc_val.t.kind == 42
        with pytest.raises(SturyValidationError):
            mod_a.GrandChild.model_validate({"t": {"kind": "wrong-mod-target"}})

        gc_wf = mod_a.GrandChildWithField.model_validate({"t": {"kind": 43}, "extra": 7})
        assert isinstance(gc_wf.t, mod_a.LocalTarget) and gc_wf.t.kind == 43 and gc_wf.extra == 7
        with pytest.raises(SturyValidationError):
            mod_a.GrandChildWithField.model_validate({"t": {"kind": "wrong"}, "extra": 7})

        ugc = mod_a.UnshadowedGrandChild.model_validate({"t": {"n": 99}})
        assert isinstance(ugc.t, mod_a.OnlyLocalTarget) and ugc.t.n == 99
        with pytest.raises(SturyValidationError):
            mod_a.UnshadowedGrandChild.model_validate({"t": {"n": "bad"}})

        # 6. Cross-module base class resolves its own annotations in its defining module's globals.
        cc = mod_b.CrossChild.model_validate({"tag": {"code": 101}, "own_tag": {"code": "abc"}})
        assert isinstance(cc.tag, mod_a.Tag) and cc.tag.code == 101
        assert isinstance(cc.own_tag, mod_b.Tag) and cc.own_tag.code == "abc"
        with pytest.raises(SturyValidationError):
            mod_b.CrossChild.model_validate({"tag": {"code": "not-int"}, "own_tag": {"code": "abc"}})

        # 7. Explicit `_types_namespace` overrides cached out-of-scope local hints cleanly.
        class OverridePayload(Model):
            v: bool

        mod_a.LocalInner.model_rebuild(_types_namespace={"Payload": OverridePayload})
        overridden = mod_a.LocalInner.model_validate({"payload": {"v": True}})
        assert isinstance(overridden.payload, OverridePayload) and overridden.payload.v is True
    finally:
        sys.modules.pop(mod_a_name, None)
        sys.modules.pop(mod_b_name, None)


def test_empty_tuple_validation_and_json_schema() -> None:
    import pyarrow as pa
    from typing import Tuple

    class EmptyTupleModel(Model):
        t_builtin: tuple[()]
        t_typing: Tuple[()]
        t_bare_builtin: tuple
        t_bare_typing: Tuple

    # Draft 2020-12 JSON Schema: fixed 0-tuple omits empty `prefixItems`, sets minItems=maxItems=0.
    schema = EmptyTupleModel.model_json_schema()
    for prop_name in ("t_builtin", "t_typing"):
        prop = schema["properties"][prop_name]
        assert prop["type"] == "array"
        assert prop["minItems"] == 0
        assert prop["maxItems"] == 0
        assert "prefixItems" not in prop

    for prop_name in ("t_bare_builtin", "t_bare_typing"):
        prop = schema["properties"][prop_name]
        assert prop["type"] == "array"
        assert "prefixItems" not in prop
        assert "minItems" not in prop
        assert "maxItems" not in prop

    # Valid empty tuples across Python, JSON, YAML, and Arrow paths.
    for res in (
        EmptyTupleModel.model_validate(
            {
                "t_builtin": (),
                "t_typing": [],
                "t_bare_builtin": (1, "a"),
                "t_bare_typing": [2, "b"],
            }
        ),
        EmptyTupleModel.model_validate_json(
            b'{"t_builtin": [], "t_typing": [], "t_bare_builtin": [1, "a"], "t_bare_typing": [2, "b"]}'
        ),
        EmptyTupleModel.model_validate_bytes(
            b"t_builtin: []\nt_typing: []\nt_bare_builtin: [1, a]\nt_bare_typing: [2, b]\n",
            "yaml",
        ),
    ):
        assert res.t_builtin == ()
        assert res.t_typing == ()
        assert res.t_bare_builtin == (1, "a")
        assert res.t_bare_typing == (2, "b")

    # Non-empty sequences (scalar or container element) fail with `tuple_length`.
    for fn in (
        lambda: EmptyTupleModel.model_validate(
            {"t_builtin": (1,), "t_typing": [{}], "t_bare_builtin": (), "t_bare_typing": ()}
        ),
        lambda: EmptyTupleModel.model_validate_json(
            b'{"t_builtin": [1], "t_typing": [{}], "t_bare_builtin": [], "t_bare_typing": []}'
        ),
        lambda: EmptyTupleModel.model_validate_bytes(
            b"t_builtin: [1]\nt_typing: [{}]\nt_bare_builtin: []\nt_bare_typing: []\n",
            "yaml",
        ),
    ):
        with pytest.raises(SturyValidationError) as exc_info:
            fn()
        errs = exc_info.value.errors()
        assert [(tuple(e["loc"]), e["type"]) for e in errs] == [
            (("t_builtin",), "tuple_length"),
            (("t_typing",), "tuple_length"),
        ]

    # Standalone TypeAdapter for `tuple[()]` and `typing.Tuple[()]`.
    for tp in (tuple[()], Tuple[()]):
        ta = TypeAdapter(tp)
        ta_schema = ta.json_schema()
        assert ta_schema["type"] == "array"
        assert ta_schema["minItems"] == 0
        assert ta_schema["maxItems"] == 0
        assert "prefixItems" not in ta_schema
        assert ta.validate_python(()) == ()
        assert ta.validate_python([]) == ()
        assert ta.validate_json(b"[]") == ()
        for bad_fn in (lambda: ta.validate_python([1]), lambda: ta.validate_json(b"[1]")):
            with pytest.raises(SturyValidationError) as exc_ta:
                bad_fn()
            assert exc_ta.value.errors()[0]["type"] == "tuple_length"

    # VectorBatch/Arrow path (Arrow RecordBatch).
    class ArrowEmptyTupleRow(Model):
        t_builtin: tuple[()]
        t_typing: Tuple[()]

    rb_ok = pa.RecordBatch.from_arrays(
        [pa.array([[]], type=pa.list_(pa.int64())), pa.array([[]], type=pa.list_(pa.int64()))],
        names=["t_builtin", "t_typing"],
    )
    rows_ok = ArrowEmptyTupleRow.model_validate_many(rb_ok)
    assert len(rows_ok) == 1
    assert rows_ok[0].t_builtin == ()
    assert rows_ok[0].t_typing == ()

    rb_bad = pa.RecordBatch.from_arrays(
        [pa.array([[1]], type=pa.list_(pa.int64())), pa.array([[2]], type=pa.list_(pa.int64()))],
        names=["t_builtin", "t_typing"],
    )
    with pytest.raises(SturyValidationError) as exc_arrow:
        ArrowEmptyTupleRow.model_validate_many(rb_bad)
    assert [(tuple(e["loc"]), e["type"]) for e in exc_arrow.value.errors()] == [
        (("t_builtin",), "tuple_length"),
        (("t_typing",), "tuple_length"),
    ]


def test_cyclic_model_serializer_and_wrap_dump_depth_and_cycles() -> None:
    import json

    # 1. Cyclic `@model_serializer` (`return self` and `return {"self": self}`) under
    #    `model_dump_json(exclude_none=True)` detects cycle on 1st call (matching exclude_none=False).
    self_calls: list[int] = []
    dict_calls: list[int] = []

    class ReturnSelfSer(Model):
        x: int = 1

        @model_serializer(mode="plain")
        def _ser(self) -> Any:
            self_calls.append(1)
            return self

    class ReturnDictSelfSer(Model):
        x: int = 1

        @model_serializer(mode="plain")
        def _ser(self) -> Any:
            dict_calls.append(1)
            return {"self": self}

    class HostDirect(Model):
        child: ReturnSelfSer = Field(default_factory=ReturnSelfSer)

    class HostDict(Model):
        child: ReturnDictSelfSer = Field(default_factory=ReturnDictSelfSer)

    class HostComputed(Model):
        @computed_field
        def comp(self) -> ReturnDictSelfSer:
            return ReturnDictSelfSer()

    class HostExtra(Model):
        model_config: ConfigDict = {"extra": "allow"}

    for exclude_none in (False, True):
        self_calls.clear()
        with pytest.raises(stury.SturyError, match="circular reference"):
            HostDirect().model_dump_json(exclude_none=exclude_none)
        assert len(self_calls) == 1

        dict_calls.clear()
        with pytest.raises(stury.SturyError, match="circular reference"):
            HostDict().model_dump_json(exclude_none=exclude_none)
        assert len(dict_calls) == 1

        dict_calls.clear()
        with pytest.raises(stury.SturyError, match="circular reference"):
            HostComputed().model_dump_json(exclude_none=exclude_none)
        assert len(dict_calls) == 1

        dict_calls.clear()
        with pytest.raises(stury.SturyError, match="circular reference"):
            HostExtra(ext=ReturnDictSelfSer()).model_dump_json(exclude_none=exclude_none)
        assert len(dict_calls) == 1

    # Non-cyclic DAG reuse of the same `@model_serializer` instance across sibling fields still works.
    shared_calls: list[int] = []

    class SharedLeaf(Model):
        v: int = 5

        @model_serializer(mode="plain")
        def _ser(self) -> Any:
            shared_calls.append(1)
            return {"v": self.v}

    class DagHost(Model):
        a: SharedLeaf
        b: SharedLeaf

    leaf = SharedLeaf()
    shared_calls.clear()
    assert json.loads(DagHost(a=leaf, b=leaf).model_dump_json(exclude_none=True)) == {
        "a": {"v": 5},
        "b": {"v": 5},
    }
    assert len(shared_calls) == 2

    # 2. Wrap serializer calling `handler()` twice succeeds cleanly.
    class DoubleHandlerWrap(Model):
        x: int

        @model_serializer(mode="wrap")
        def _wrap(self, handler: Any) -> Any:
            return {"first": handler(), "second": handler()}

    dh = DoubleHandlerWrap(x=4)
    assert dh.model_dump() == {"first": {"x": 4}, "second": {"x": 4}}
    assert json.loads(dh.model_dump_json()) == {"first": {"x": 4}, "second": {"x": 4}}

    # 3. `A -> B(wrap) -> A` cycle detection with single traversal (`calls == 1`) across all dump paths.
    wrap_calls: list[int] = []

    class WrapB(Model):
        a: Any = None

        @model_serializer(mode="wrap")
        def _wrap(self, handler: Any) -> Any:
            wrap_calls.append(1)
            return handler()

    class PlainA(Model):
        b: Any = None

    a = PlainA()
    b = WrapB(a=a)
    a.b = b

    for fn in (
        lambda: a.model_dump(),
        lambda: a.model_dump(mode="json"),
        lambda: a.model_dump_json(exclude_none=False),
        lambda: a.model_dump_json(exclude_none=True),
    ):
        wrap_calls.clear()
        with pytest.raises(stury.SturyError, match="circular reference"):
            fn()
        assert len(wrap_calls) == 1

    # Self-cycle inside a `@model_serializer(mode="wrap")` model.
    wrap_calls.clear()
    self_wrap = WrapB()
    self_wrap.a = self_wrap
    with pytest.raises(stury.SturyError, match="circular reference"):
        self_wrap.model_dump()
    assert len(wrap_calls) == 1

    # 4. Deep non-cyclic recursive `@model_serializer(mode="wrap")` chain hits `MAX_MODEL_DEPTH`
    #    (`SturyError`, NOT `RecursionError`).
    class DeepWrapNode(Model):
        child: Any = None

        @model_serializer(mode="wrap")
        def _wrap(self, handler: Any) -> Any:
            return handler()

    root = DeepWrapNode()
    cur = root
    for _ in range(300):
        nxt = DeepWrapNode()
        cur.child = nxt
        cur = nxt

    for fn in (
        lambda: root.model_dump(),
        lambda: root.model_dump(mode="json"),
        lambda: root.model_dump_json(exclude_none=False),
        lambda: root.model_dump_json(exclude_none=True),
    ):
        with pytest.raises(stury.SturyError, match="max serialization depth exceeded"):
            fn()


def test_subclass_name_shadowing_hint_resolution() -> None:
    import sys
    import types

    mod_a_name = "_stury_shadow_name_mod_a"
    mod_b_name = "_stury_shadow_name_mod_b"
    mod_a = types.ModuleType(mod_a_name)
    mod_b = types.ModuleType(mod_b_name)
    sys.modules[mod_a_name] = mod_a
    sys.modules[mod_b_name] = mod_b
    try:
        code_a = (
            "from __future__ import annotations\n"
            "from stury import Model\n"
            "\n"
            "class Tag(Model):\n"
            "    code: int\n"
            "\n"
            "class CrossBase(Model):\n"
            "    tag: Tag\n"
            "\n"
            "class Node(Model):\n"
            "    val: int\n"
            "    nxt: Node | None = None\n"
            "\n"
            "class Namespace:\n"
            "    class Tag(CrossBase):\n"
            "        label: str\n"
            "        own: Tag | None = None\n"
            "\n"
            "    class Node(Node):\n"
            "        label: str\n"
            "        sub_nxt: Node | None = None\n"
            "\n"
            "def make_local_shadowed():\n"
            "    class Tag(Model):\n"
            "        code: int\n"
            "    class LocalBase(Model):\n"
            "        tag: Tag\n"
            "    class Tag(LocalBase):\n"
            "        label: str\n"
            "    return Tag, LocalBase, LocalBase.__stury_resolved_hints__['tag']\n"
        )
        exec(code_a, mod_a.__dict__)

        code_b = (
            "from __future__ import annotations\n"
            "from stury import Model\n"
            f"from {mod_a_name} import CrossBase, Node as BaseNode\n"
            "\n"
            "class Tag(CrossBase):\n"
            "    label: str\n"
            "    own_tag: Tag | None = None\n"
            "\n"
            "class Node(BaseNode):\n"
            "    label: str\n"
            "    sub_nxt: Node | None = None\n"
        )
        exec(code_b, mod_b.__dict__)

        # 1. Cross-module `mod_b.Tag(mod_a.CrossBase)` keeps `tag: mod_a.Tag` while
        #    resolving `own_tag` to `mod_b.Tag`.
        bt = mod_b.Tag.model_validate(
            {
                "tag": {"code": 7},
                "label": "outer",
                "own_tag": {"tag": {"code": 8}, "label": "inner"},
            }
        )
        assert type(bt.tag) is mod_a.Tag and bt.tag.code == 7
        assert type(bt.own_tag) is mod_b.Tag and bt.own_tag.label == "inner"
        assert type(bt.own_tag.tag) is mod_a.Tag and bt.own_tag.tag.code == 8
        with pytest.raises(SturyValidationError):
            mod_b.Tag.model_validate({"tag": {"code": "bad"}, "label": "outer"})
        with pytest.raises(SturyValidationError):
            mod_b.Tag.model_validate(
                {"tag": {"code": 7}, "label": "outer", "own_tag": {"tag": {"code": 8}}}
            )

        # 2. Cross-module `mod_b.Node(mod_a.Node)` preserves self-recursive `nxt: mod_a.Node`
        #    while resolving `sub_nxt` to `mod_b.Node`.
        bn = mod_b.Node.model_validate(
            {
                "val": 1,
                "label": "root",
                "nxt": {"val": 2, "nxt": {"val": 3}},
                "sub_nxt": {"val": 4, "label": "child"},
            }
        )
        assert type(bn.nxt) is mod_a.Node and bn.nxt.val == 2
        assert type(bn.nxt.nxt) is mod_a.Node and bn.nxt.nxt.val == 3
        assert type(bn.sub_nxt) is mod_b.Node and bn.sub_nxt.label == "child"
        with pytest.raises(SturyValidationError):
            mod_b.Node.model_validate({"val": 1, "label": "root", "sub_nxt": {"val": 4}})

        # 3. Same-module nested `Namespace.Tag(CrossBase)` and `Namespace.Node(Node)`.
        nt = mod_a.Namespace.Tag.model_validate(
            {
                "tag": {"code": 10},
                "label": "ns-outer",
                "own": {"tag": {"code": 11}, "label": "ns-inner"},
            }
        )
        assert type(nt.tag) is mod_a.Tag and nt.tag.code == 10
        assert type(nt.own) is mod_a.Namespace.Tag and nt.own.label == "ns-inner"
        assert type(nt.own.tag) is mod_a.Tag and nt.own.tag.code == 11
        with pytest.raises(SturyValidationError):
            mod_a.Namespace.Tag.model_validate({"tag": {"code": "bad"}, "label": "ns"})

        nn = mod_a.Namespace.Node.model_validate(
            {
                "val": 1,
                "label": "ns-root",
                "nxt": {"val": 2},
                "sub_nxt": {"val": 3, "label": "ns-child"},
            }
        )
        assert type(nn.nxt) is mod_a.Node and nn.nxt.val == 2
        assert type(nn.sub_nxt) is mod_a.Namespace.Node and nn.sub_nxt.label == "ns-child"
        with pytest.raises(SturyValidationError):
            mod_a.Namespace.Node.model_validate(
                {"val": 1, "label": "ns-root", "sub_nxt": {"val": 3}}
            )

        # 4. Same-function redefinition shadowing `Tag(LocalBase)`.
        LocalSubTag, _, orig_local_tag = mod_a.make_local_shadowed()
        lt = LocalSubTag.model_validate({"tag": {"code": 55}, "label": "loc"})
        assert type(lt.tag) is orig_local_tag and lt.tag.code == 55
        with pytest.raises(SturyValidationError):
            LocalSubTag.model_validate({"tag": {"code": "bad"}, "label": "loc"})
    finally:
        sys.modules.pop(mod_a_name, None)
        sys.modules.pop(mod_b_name, None)


def test_pretty_json_exclude_none_model_serializer_and_enum_cyclic_ser() -> None:
    # 1. `model_dump_bytes("json", exclude_none=True, compact=False)` preserves exact
    #    2-space JSON indentation when `@model_serializer` returns `None` vs a `dict`.
    class SerNone(Model):
        x: int = 1

        @model_serializer(mode="plain")
        def _ser(self) -> Any:
            return None

    class SerDict(Model):
        x: int = 1

        @model_serializer(mode="plain")
        def _ser(self) -> Any:
            return {"a": self.x, "nested": [2, 3]}

    class DictEnum(enum.Enum):
        ITEM = SerDict(x=9)
        EMPTY = SerNone()

    class PrettyHost(Model):
        dropped: SerNone = Field(default_factory=SerNone)
        dropped_enum: DictEnum = DictEnum.EMPTY
        kept: SerDict = Field(default_factory=SerDict)
        kept_enum: DictEnum = DictEnum.ITEM

    class AllDroppedHost(Model):
        dropped: SerNone = Field(default_factory=SerNone)
        dropped_enum: DictEnum = DictEnum.EMPTY

    assert AllDroppedHost().model_dump_bytes("json", exclude_none=True, compact=False) == b"{}"

    pretty = PrettyHost().model_dump_bytes("json", exclude_none=True, compact=False).decode("utf-8")
    expected = (
        "{\n"
        '  "kept": {\n'
        '    "a": 1,\n'
        '    "nested": [\n'
        "      2,\n"
        "      3\n"
        "    ]\n"
        "  },\n"
        '  "kept_enum": {\n'
        '    "a": 9,\n'
        '    "nested": [\n'
        "      2,\n"
        "      3\n"
        "    ]\n"
        "  }\n"
        "}"
    )
    assert pretty == expected

    # 2. Cyclic frozen `@model_serializer` wrapped inside an `Enum.value` under
    #    `model_dump_json(exclude_none=True)` triggers single call + circular reference error.
    enum_dict_calls: list[int] = []
    enum_self_calls: list[int] = []

    class FrozenDictCycle(Model):
        model_config: ConfigDict = {"frozen": True}
        x: int = 1

        @model_serializer(mode="plain")
        def _ser(self) -> Any:
            enum_dict_calls.append(1)
            return {"self": self}

    class FrozenSelfCycle(Model):
        model_config: ConfigDict = {"frozen": True}
        x: int = 1

        @model_serializer(mode="plain")
        def _ser(self) -> Any:
            enum_self_calls.append(1)
            return self

    class CyclicModelEnum(enum.Enum):
        DICT_LOOP = FrozenDictCycle()
        SELF_LOOP = FrozenSelfCycle()

    class EnumCycleHost(Model):
        item: CyclicModelEnum

    for exclude_none in (False, True):
        enum_dict_calls.clear()
        with pytest.raises(stury.SturyError, match="circular reference"):
            EnumCycleHost(item=CyclicModelEnum.DICT_LOOP).model_dump_json(
                exclude_none=exclude_none
            )
        assert len(enum_dict_calls) == 1

        enum_self_calls.clear()
        with pytest.raises(stury.SturyError, match="circular reference"):
            EnumCycleHost(item=CyclicModelEnum.SELF_LOOP).model_dump_json(
                exclude_none=exclude_none
            )
        assert len(enum_self_calls) == 1


def test_py39_py310_co_qualname_absent_local_scope_suffix_matching() -> None:
    import types
    from stury.models import (
        _caller_localns,
        _caller_scope_prefix,
        _same_local_scope,
    )

    def _fake_cls(module: str, qualname: str) -> type:
        cls = type(qualname.rsplit(".", 1)[-1], (), {})
        cls.__module__ = module
        cls.__qualname__ = qualname
        return cls

    mod = "_stury_fake_py39_mod"
    py39_code = types.SimpleNamespace(co_name="inner")
    py39_frame = types.SimpleNamespace(
        f_code=py39_code,
        f_globals={"__name__": mod},
        f_locals={"Payload": int},
    )

    # Without `co_qualname`, `_caller_scope_prefix` produces a leading-dot suffix marker.
    suffix_prefix = _caller_scope_prefix(py39_code)
    assert suffix_prefix == ".inner.<locals>."

    top_fn_cls = _fake_cls(mod, "inner.<locals>.Local")
    method_cls = _fake_cls(mod, "Holder.inner.<locals>.Local")
    nested_fn_cls = _fake_cls(mod, "outer.<locals>.inner.<locals>.Local")
    partial_name_cls = _fake_cls(mod, "my_inner.<locals>.Local")
    method_partial_cls = _fake_cls(mod, "Holder.my_inner.<locals>.Local")
    deeper_cls = _fake_cls(mod, "outer.<locals>.inner.<locals>.deeper.<locals>.Local")
    module_cls = _fake_cls(mod, "Local")
    other_mod_cls = _fake_cls("_stury_other_mod", "Holder.inner.<locals>.Local")

    # Suffix matching in `_same_local_scope` (used by `TypeAdapter.__init__` on Python 3.9/3.10).
    assert _same_local_scope(top_fn_cls, mod, suffix_prefix) is True
    assert _same_local_scope(method_cls, mod, suffix_prefix) is True
    assert _same_local_scope(nested_fn_cls, mod, suffix_prefix) is True
    assert _same_local_scope(partial_name_cls, mod, suffix_prefix) is False
    assert _same_local_scope(method_partial_cls, mod, suffix_prefix) is False
    assert _same_local_scope(deeper_cls, mod, suffix_prefix) is False
    assert _same_local_scope(module_cls, mod, suffix_prefix) is False
    assert _same_local_scope(other_mod_cls, mod, suffix_prefix) is False

    # `_caller_localns` accepts suffix matches when `co_qualname` is absent and preserves
    # the exact `origin_prefix` from `cls.__qualname__`.
    for cls_ok, origin in (
        (top_fn_cls, "inner.<locals>."),
        (method_cls, "Holder.inner.<locals>."),
        (nested_fn_cls, "outer.<locals>.inner.<locals>."),
    ):
        lns, scope = _caller_localns(cls_ok, py39_frame, origin)
        assert lns == {"Payload": int}
        assert scope == (mod, origin)

    for cls_bad, origin in (
        (partial_name_cls, "my_inner.<locals>."),
        (method_partial_cls, "Holder.my_inner.<locals>."),
        (deeper_cls, "outer.<locals>.inner.<locals>.deeper.<locals>."),
        (other_mod_cls, "Holder.inner.<locals>."),
    ):
        assert _caller_localns(cls_bad, py39_frame, origin) == (None, None)

    # Python 3.11+ (`co_qualname` present) remains strictly exact.
    py311_code = types.SimpleNamespace(co_name="inner", co_qualname="inner")
    py311_frame = types.SimpleNamespace(
        f_code=py311_code,
        f_globals={"__name__": mod},
        f_locals={"Payload": int},
    )
    exact_prefix = _caller_scope_prefix(py311_code)
    assert exact_prefix == "inner.<locals>."
    assert _same_local_scope(top_fn_cls, mod, exact_prefix) is True
    assert _same_local_scope(method_cls, mod, exact_prefix) is False
    assert _same_local_scope(nested_fn_cls, mod, exact_prefix) is False
    assert _caller_localns(top_fn_cls, py311_frame, "inner.<locals>.") == (
        {"Payload": int},
        (mod, "inner.<locals>."),
    )
    assert _caller_localns(method_cls, py311_frame, "Holder.inner.<locals>.") == (None, None)
    assert _caller_localns(nested_fn_cls, py311_frame, "outer.<locals>.inner.<locals>.") == (
        None,
        None,
    )


def test_hint_resolution_empty_locals_builtin_shadow_and_explicit_rebuild() -> None:
    import builtins
    import sys
    import types

    mod_name = "_stury_hint_edge_cases_mod"
    mod = types.ModuleType(mod_name)
    sys.modules[mod_name] = mod
    try:
        code = (
            "from __future__ import annotations\n"
            "from stury import Model\n"
            "\n"
            "class ForwardBase(Model):\n"
            "    target: LaterTarget | None = None\n"
            "\n"
            "def make_empty_local_subclass():\n"
            "    class LaterTarget(ForwardBase):\n"
            "        label: str\n"
            "        own: LaterTarget | None = None\n"
            "    return LaterTarget\n"
            "\n"
            "EmptyLocalSub = make_empty_local_subclass()\n"
            "\n"
            "class LaterTarget(Model):\n"
            "    code: int\n"
            "\n"
            "class BytesBase(Model):\n"
            "    payload: bytes\n"
            "\n"
            "class bytes(BytesBase):\n"
            "    extra: int = 1\n"
            "    own: bytes | None = None\n"
            "\n"
            "class Payload(Model):\n"
            "    module_tag: str\n"
            "\n"
            "class Other(Model):\n"
            "    module_other: str\n"
            "\n"
            "class OverridePayload(Model):\n"
            "    override_flag: bool\n"
            "\n"
            "def make_local_bases():\n"
            "    class Payload(Model):\n"
            "        local_id: int\n"
            "    class Other(Model):\n"
            "        local_other: int\n"
            "    class PlainMixin:\n"
            "        mixin_payload: Payload\n"
            "    class LocalBase(PlainMixin, Model):\n"
            "        payload: Payload\n"
            "        items: list[Payload]\n"
            "    class LocalInner(Model):\n"
            "        payload: Payload\n"
            "        other: Other\n"
            "    return LocalBase, LocalInner, Payload, Other\n"
            "\n"
            "LocalBase, LocalInner, LocalPayload, LocalOther = make_local_bases()\n"
            "\n"
            "class Child(LocalBase):\n"
            "    extra: Extra\n"
            "\n"
            "class Extra(Model):\n"
            "    note: str\n"
        )
        exec(code, mod.__dict__)

        # (a) Empty-locals function subclassing a module-level base with a forward ref
        #     to the subclass name must not hijack `ForwardBase.target` into a local SelfRef.
        assert mod.EmptyLocalSub.__stury_resolved_hints__["target"] == "LaterTarget | None"
        pre = mod.EmptyLocalSub.model_validate({"label": "pre", "target": {"code": 1}})
        assert pre.label == "pre" and pre.target == {"code": 1}

        mod.EmptyLocalSub.model_rebuild()
        rebuilt = mod.EmptyLocalSub.model_validate(
            {
                "label": "root",
                "target": {"code": 42},
                "own": {"label": "child", "target": {"code": 43}},
            }
        )
        assert type(rebuilt.target) is mod.LaterTarget and rebuilt.target.code == 42
        assert type(rebuilt.own) is mod.EmptyLocalSub and rebuilt.own.label == "child"
        assert type(rebuilt.own.target) is mod.LaterTarget and rebuilt.own.target.code == 43
        with pytest.raises(SturyValidationError):
            mod.EmptyLocalSub.model_validate({"label": "root", "target": {"label": "wrong"}})

        # (b) Subclass named after a builtin (`class bytes(BytesBase):`) must preserve
        #     `BytesBase.payload: builtins.bytes` instead of hijacking it into a SelfRef.
        assert mod.bytes.__stury_resolved_hints__["payload"] is builtins.bytes
        b = mod.bytes.model_validate(
            {"payload": b"abc", "extra": 2, "own": {"payload": b"def"}}
        )
        assert b.payload == b"abc" and b.extra == 2
        assert type(b.own) is mod.bytes and b.own.payload == b"def"
        with pytest.raises(SturyValidationError):
            mod.bytes.model_validate({"payload": {"payload": b"nested"}})

        # (c) `Child.model_rebuild(_types_namespace={"Extra": Extra})` must preserve the
        #     out-of-scope local base's cached shadowed field types (direct, generic, and
        #     mixin-inherited), while explicit overrides on `LocalInner` still apply.
        mod.Child.model_rebuild(_types_namespace={"Extra": mod.Extra})
        assert mod.Child.__stury_resolved_hints__["payload"] is mod.LocalPayload
        assert mod.Child.__stury_resolved_hints__["mixin_payload"] is mod.LocalPayload
        assert mod.Child.__stury_resolved_hints__["items"] == list[mod.LocalPayload]
        assert mod.Child.__stury_resolved_hints__["extra"] is mod.Extra
        c = mod.Child.model_validate(
            {
                "payload": {"local_id": 1},
                "mixin_payload": {"local_id": 2},
                "items": [{"local_id": 3}],
                "extra": {"note": "ok"},
            }
        )
        assert type(c.payload) is mod.LocalPayload and c.payload.local_id == 1
        assert type(c.mixin_payload) is mod.LocalPayload and c.mixin_payload.local_id == 2
        assert len(c.items) == 1 and type(c.items[0]) is mod.LocalPayload and c.items[0].local_id == 3
        assert type(c.extra) is mod.Extra and c.extra.note == "ok"
        with pytest.raises(SturyValidationError):
            mod.Child.model_validate(
                {
                    "payload": {"module_tag": "hijacked"},
                    "mixin_payload": {"local_id": 2},
                    "items": [{"local_id": 3}],
                    "extra": {"note": "ok"},
                }
            )

        mod.LocalInner.model_rebuild(_types_namespace={"Payload": mod.OverridePayload})
        assert mod.LocalInner.__stury_resolved_hints__["payload"] is mod.OverridePayload
        assert mod.LocalInner.__stury_resolved_hints__["other"] is mod.LocalOther
        li = mod.LocalInner.model_validate(
            {"payload": {"override_flag": True}, "other": {"local_other": 9}}
        )
        assert type(li.payload) is mod.OverridePayload and li.payload.override_flag is True
        assert type(li.other) is mod.LocalOther and li.other.local_other == 9
        with pytest.raises(SturyValidationError):
            mod.LocalInner.model_validate(
                {"payload": {"local_id": 1}, "other": {"local_other": 9}}
            )
        with pytest.raises(SturyValidationError):
            mod.LocalInner.model_validate(
                {"payload": {"override_flag": True}, "other": {"module_other": "hijacked"}}
            )
    finally:
        sys.modules.pop(mod_name, None)


def test_yaml_merge_anchor_duplicate_key_policies() -> None:
    """YAML `<<` merge anchors enforce `duplicate_keys="refuse"` and mixed nested policies."""

    class InnerRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        a: int
        b: int

    class OuterLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last", "extra": "ignore"}
        inner: InnerRefuse

    class RefuseWrapper(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse", "extra": "ignore"}
        item: InnerRefuse

    # Explicit direct key overrides a merged `<<` key even under `duplicate_keys="refuse"`.
    override_yaml = (
        b"base: &base\n"
        b"  a: 1\n"
        b"  b: 2\n"
        b"item:\n"
        b"  <<: *base\n"
        b"  a: 10\n"
    )
    ok_item = RefuseWrapper.model_validate_bytes(override_yaml, format="yaml")
    assert ok_item.item.a == 10
    assert ok_item.item.b == 2

    # Duplicate explicit keys alongside `<<` fail with `duplicate_key` under `refuse`.
    dup_direct_yaml = (
        b"base: &base\n"
        b"  a: 1\n"
        b"  b: 2\n"
        b"item:\n"
        b"  <<: *base\n"
        b"  a: 10\n"
        b"  a: 20\n"
    )
    with pytest.raises(SturyValidationError) as exc_refuse:
        RefuseWrapper.model_validate_bytes(dup_direct_yaml, format="yaml")
    assert any(e["type"] == "duplicate_key" for e in exc_refuse.value.errors())

    # Mixed nested policy: `OuterLast(extra="ignore")` still rejects duplicates inside `InnerRefuse`.
    mixed_dup_inner_yaml = (
        b"base: &base\n"
        b"  a: 1\n"
        b"  b: 2\n"
        b"ignored:\n"
        b"  x: 1\n"
        b"  x: 2\n"
        b"inner:\n"
        b"  <<: *base\n"
        b"  a: 10\n"
        b"  a: 20\n"
    )
    with pytest.raises(SturyValidationError) as exc_mixed:
        OuterLast.model_validate_bytes(mixed_dup_inner_yaml, format="yaml")
    assert any(e["type"] == "duplicate_key" for e in exc_mixed.value.errors())

    # Duplicate key override on `OuterLast` (plus duplicate inside ignored extra) with clean `inner` succeeds.
    mixed_outer_dup_yaml = (
        b"base: &base\n"
        b"  a: 1\n"
        b"  b: 2\n"
        b"ignored:\n"
        b"  x: 1\n"
        b"  x: 2\n"
        b"inner:\n"
        b"  a: 0\n"
        b"  b: 0\n"
        b"inner:\n"
        b"  <<: *base\n"
    )
    parsed = OuterLast.model_validate_bytes(mixed_outer_dup_yaml, format="yaml")
    assert parsed.inner.a == 1
    assert parsed.inner.b == 2



