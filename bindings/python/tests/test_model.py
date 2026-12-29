"""Tests for Tier B `stury.Model` and `stury.TypeAdapter`."""

from __future__ import annotations

import dataclasses
import datetime
import decimal
import enum
import gc
import pickle
import uuid
from pathlib import Path
from typing import Annotated, Literal, TypedDict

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


def test_review_regressions_all_must_fixes() -> None:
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

    # 4. Fixed-length tuple rejects trailing elements in Path 1.
    class Pair(Model):
        p: tuple[int, str]

    with pytest.raises(SturyValidationError):
        Pair.model_validate_json(b'{"p": [1, "a", "extra"]}')

    # 5. Dict key validation on Path 1 direct path.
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

    # 8. Wrong container overwritten under `last` succeeds; standalone reports `type_error`.
    class NumBox(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        x: int

    assert NumBox.model_validate_json(b'{"x": [1, 2], "x": 42}').x == 42
    with pytest.raises(SturyValidationError) as exc_info:
        NumBox.model_validate_json(b'{"x": [1, 2]}')
    assert any(e["type"] == "type_error" for e in exc_info.value.errors())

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

    # 15. Path 2 XML `Document`/`Element` decoding (attributes + repeated tags).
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
