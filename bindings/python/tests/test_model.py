"""Tests for `stury.Model` and `stury.TypeAdapter`."""

from __future__ import annotations

import contextlib
import dataclasses
import datetime
import decimal
import enum
import gc
import json
import pickle
import sys
import types
import uuid
from pathlib import Path
from typing import Annotated, Any, Callable, Iterator, Literal, TypedDict, Union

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


def _make_chain_py(depth: int, leaf: dict[str, Any]) -> dict[str, Any]:
    cur: dict[str, Any] = dict(leaf)
    for _ in range(depth):
        cur = {"children": [cur]}
    return cur


def _make_chain_json(depth: int, leaf: bytes) -> bytes:
    return b'{"children":[' * depth + leaf + b"]}" * depth


def _assert_val_err(
    fn: Callable[[], Any],
    expected: list[tuple[tuple[Any, ...], str]],
    *,
    hook_log: list[Any] | None = None,
) -> None:
    if hook_log is not None:
        hook_log.clear()
    with pytest.raises(SturyValidationError) as exc:
        fn()
    assert [(tuple(e["loc"]), e["type"]) for e in exc.value.errors()] == expected
    if hook_log is not None:
        assert hook_log == []


def _assert_dup_err(
    fns: tuple[Callable[[], Any], ...],
    loc: tuple[Any, ...],
    *,
    hook_log: list[Any] | None = None,
) -> None:
    for fn in fns:
        _assert_val_err(fn, [(loc, "duplicate_key")], hook_log=hook_log)


def _assert_limit_err(*fns: Callable[[], Any]) -> None:
    for fn in fns:
        with pytest.raises(stury.SturyLimitError, match="maximum validation nesting depth exceeded"):
            fn()


def _assert_depth_parity(
    cls: type[Model],
    leaf_py: dict[str, Any],
    leaf_json: bytes,
    ok_depth: int,
    fail_depth: int,
    *,
    check_many: bool = True,
    extra_fail_depths: tuple[int, ...] = (),
) -> None:
    ok_j = _make_chain_json(ok_depth, leaf_json)
    assert cls.model_validate(_make_chain_py(ok_depth, leaf_py)) is not None
    assert cls.model_validate_json(ok_j) is not None
    assert cls.model_validate_bytes(ok_j, "json5") is not None
    if check_many:
        assert len(cls.model_validate_many(b"[" + ok_j + b"]", "json")) == 1

    fail_j = _make_chain_json(fail_depth, leaf_json)
    fail_fns: list[Callable[[], Any]] = [
        lambda: cls.model_validate(_make_chain_py(fail_depth, leaf_py)),
        lambda: cls.model_validate_json(fail_j),
        lambda: cls.model_validate_bytes(fail_j, "json5"),
    ]
    if check_many:
        fail_fns.append(lambda: cls.model_validate_many(b"[" + fail_j + b"]", "json"))
    for d in extra_fail_depths:
        dj = _make_chain_json(d, leaf_json)
        fail_fns.append(lambda b=dj: cls.model_validate_json(b))
    _assert_limit_err(*fail_fns)


@contextlib.contextmanager
def _exec_temp_module(name: str, code: str) -> Iterator[types.ModuleType]:
    mod = types.ModuleType(name)
    sys.modules[name] = mod
    try:
        exec(code, mod.__dict__)
        yield mod
    finally:
        sys.modules.pop(name, None)


def _make_tracked_v_model(
    log: list[int],
    dup: Literal["first", "last", "refuse"] | None = None,
) -> type[Model]:
    if dup is not None:
        class _TrackedCfg(Model):
            model_config: ConfigDict = {"duplicate_keys": dup}
            v: int

            @field_validator("v")
            @classmethod
            def _track(cls, v: int) -> int:
                log.append(v)
                return v
        return _TrackedCfg

    class _Tracked(Model):
        v: int

        @field_validator("v")
        @classmethod
        def _track(cls, v: int) -> int:
            log.append(v)
            return v
    return _Tracked


def _assert_raises_val(*fns: Callable[[], Any]) -> None:
    for fn in fns:
        with pytest.raises(SturyValidationError):
            fn()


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
    # 1. dict[int, str], dict[UUID, int], etc. validate non-string Python dict keys.
    class DictKeyModel(Model):
        by_int: dict[int, str]
        by_uuid: dict[uuid.UUID, int]

    uid = uuid.uuid4()
    dkm = DictKeyModel(by_int={1: "a", 2: "b"}, by_uuid={uid: 42})
    assert dkm.by_int == {1: "a", 2: "b"} and dkm.by_uuid == {uid: 42}
    _assert_raises_val(lambda: DictKeyModel(by_int={"not_int": "a"}, by_uuid={}))

    # 2. SmartUnion prefers ModelA (fields_set_count > 0) over dict[str, Any] regardless of order.
    class ModelA(Model):
        x: int
        y: str = "d"

    for tp in (Union[ModelA, dict[str, Any]], Union[dict[str, Any], ModelA]):
        ta = TypeAdapter(tp)
        assert isinstance(ta.validate_python({"x": 1, "y": "ok"}), ModelA)
        assert isinstance(ta.validate_json(b'{"x": 1, "y": "ok"}'), ModelA)

    # 3. float subclass accepted in strict=True mode (matching int and str subclasses).
    class MyFloat(float):
        pass

    class StrictFloatModel(Model):
        model_config: ConfigDict = {"strict": True}
        x: float

    assert StrictFloatModel(x=MyFloat(3.5)).x == 3.5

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
        _assert_val_err(lambda bt=bad_tag: ta_disc.validate_python({"kind": bt, "meow": True}), [((), "union_tag_not_found")])

    # 5. Overwritten lower-priority aliases on PyDict do not fire hooks.
    seen_vals: list[Any] = []

    class AliasHookModel(Model):
        x: int = Field(validation_alias=AliasChoices("primary", "fallback"))

        @field_validator("x", mode="before")
        @classmethod
        def _record(cls, v: Any) -> Any:
            seen_vals.append(v)
            return v

    assert AliasHookModel.model_validate({"fallback": "bad_never_used", "primary": 7}).x == 7
    assert seen_vals == [7]

    # 6. `from __future__ import annotations` without `ConfigDict` imported in user module.
    with _exec_temp_module(
        "_stury_test_no_cfgdict_mod",
        "from __future__ import annotations\n"
        "from stury import Model\n"
        "class NoCfgDict(Model):\n    a: int\n    b: str = 'hi'\n"
        "def make_local():\n    class LocalBox(Model):\n        v: int\n    return LocalBox\n",
    ) as fake_mod:
        inst = fake_mod.NoCfgDict(a=42)
        assert inst.a == 42 and inst.b == "hi"
        assert fake_mod.make_local()(v=9).v == 9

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

        assert [r.k for r in DictArrowModel.model_validate_many(tbl)] == ["foo", "bar", "foo"]
        assert stury.sql(tbl, "select k from _").read_all().to_pylist() == [{"k": "foo"}, {"k": "bar"}, {"k": "foo"}]

        unnamed_struct = pa.struct([pa.field("", pa.int64())])
        batch = pa.record_batch([pa.array([1, 2], type=pa.int64())], schema=pa.schema(unnamed_struct))
        reader = pa.RecordBatchReader.from_batches(batch.schema, [batch])
        for src in (reader, batch):
            assert stury.sql(src, "select col_0 from _").read_all().to_pylist() == [{"col_0": 1}, {"col_0": 2}]

        empty_reader = pa.RecordBatchReader.from_batches(pa.schema([pa.field("col_0", pa.int64())]), [])
        assert stury.sql(empty_reader, "select col_0 from _").read_all().to_pylist() == []

    # Nested Variant Array/Object decoding through stury.query_arrow -> model_validate_many.
    vtbl = stury.query_arrow(
        b'{"v": {"nums": [1, 2], "ok": true}}\n{"v": [3, "x"]}\n', "select v from _", lang="sql", format="ndjson"
    )

    class VarRow(Model):
        v: Any

    vrows = VarRow.model_validate_many(vtbl)
    assert vrows[0].v == {"nums": [1, 2], "ok": True} and vrows[1].v == [3, "x"]


def test_cycle_detection_and_nested_local_models() -> None:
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
    with _exec_temp_module(
        "_stury_test_nested_local_models_mod",
        "from __future__ import annotations\n"
        "from stury import Model\n"
        "def make_nested():\n"
        "    class Leaf(Model):\n        v: int\n"
        "    class Mid(Model):\n        leaf: Leaf\n"
        "    class Root(Model):\n        mid: Mid\n"
        "    return Root\n",
    ) as fake_mod:
        assert fake_mod.make_nested().model_validate({"mid": {"leaf": {"v": 7}}}).mid.leaf.v == 7


def test_lexical_scoping_dict_duplicates_and_variant_schema() -> None:
    # Lexical localns scoping, self-name precedence, and discriminated union arm localns.
    with _exec_temp_module(
        "_stury_test_lexical_scope_mod",
        "from __future__ import annotations\n"
        "from datetime import date\n"
        "from typing import Annotated, Literal, Optional, Union\n"
        "from stury import Field, Model\n"
        "class ModChild(Model):\n    d: date\n"
        "def make_shadowed_local():\n"
        "    date = 'oops'\n"
        "    class Outer(Model):\n        child: ModChild\n"
        "    return Outer\n"
        "def make_self_shadow():\n"
        "    class Tree(Model):\n        x: int\n"
        "    old_tree = Tree\n"
        "    class Tree(Model):\n        y: int\n        child: Optional[Tree] = None\n"
        "    return old_tree, Tree\n"
        "def make_local_disc():\n"
        "    CatTag, DogTag = Literal['cat'], Literal['dog']\n"
        "    class Cat(Model):\n        kind: CatTag\n        lives: int\n"
        "    class Dog(Model):\n        kind: DogTag\n        bark: bool\n"
        "    class PetOwner(Model):\n"
        "        pet: Annotated[Union[Cat, Dog], Field(discriminator='kind')]\n"
        "    return PetOwner, Cat, Dog\n",
    ) as fake_mod:
        Outer = fake_mod.make_shadowed_local()
        assert Outer.model_validate({"child": {"d": "2026-01-15"}}).child.d == datetime.date(2026, 1, 15)
        _assert_raises_val(lambda: Outer.model_validate({"child": {"d": "not-a-date"}}))

        _, NewTree = fake_mod.make_self_shadow()
        t = NewTree.model_validate({"y": 1, "child": {"y": 2}})
        assert t.y == 1 and t.child is not None and t.child.y == 2

        PetOwner, Cat, Dog = fake_mod.make_local_disc()
        oc = PetOwner.model_validate({"pet": {"kind": "cat", "lives": 9}})
        od = PetOwner.model_validate({"pet": {"kind": "dog", "bark": True}})
        assert isinstance(oc.pet, Cat) and oc.pet.lives == 9
        assert isinstance(od.pet, Dog) and od.pet.bark is True

    # Shadowed duplicate keys in CapturedVal dict do not fire hooks or corrupt SmartUnion scores.
    dup_payload = b'{"items": {"a": {"v": 1}, "a": {"v": 2}}}'
    for mode, expected in (("last", 2), ("first", 1)):
        seen: list[int] = []
        Scored = _make_tracked_v_model(seen, mode)

        class _Bag(Model):
            model_config: ConfigDict = {"duplicate_keys": mode}
            items: Union[dict[str, Scored], list[int]]  # type: ignore[valid-type]

        bag = _Bag.model_validate_json(dup_payload)
        assert isinstance(bag.items, dict) and bag.items["a"].v == expected and seen == [expected]

    ScoredRef = _make_tracked_v_model([], "first")

    class BagRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        items: Union[dict[str, ScoredRef], list[int]]  # type: ignore[valid-type]

    _assert_raises_val(lambda: BagRefuse.model_validate_json(dup_payload))

    # Reject dictionary-encoded, non-binary, or top-level arrow.parquet.variant schemas.
    try:
        import pyarrow as pa
    except ImportError:
        pa = None
    if pa is not None:
        ext_meta = {b"ARROW:extension:name": b"arrow.parquet.variant"}
        bin_zero = pa.array([b"\x00"], type=pa.binary())
        dict_bin = pa.DictionaryArray.from_arrays(pa.array([0], type=pa.int8()), pa.array([b"\x01\x00"], type=pa.binary()))
        for meta_col, err_match in (
            (dict_bin, "must not be dictionary-encoded"),
            (pa.array(["meta"], type=pa.string()), "must be binary"),
        ):
            s_arr = pa.StructArray.from_arrays([meta_col, bin_zero], names=["metadata", "value"])
            tbl = pa.table({"v": s_arr}, schema=pa.schema([pa.field("v", s_arr.type, metadata=ext_meta)]))
            with pytest.raises(stury.SturyError, match=err_match):
                stury.sql(tbl, "select v from _")

        valid_var = pa.StructArray.from_arrays([pa.array([b"\x01\x00"], type=pa.binary()), bin_zero], names=["metadata", "value"])
        top_batch = pa.RecordBatch.from_arrays(
            [pa.array([b"\x01\x00"], type=pa.binary()), bin_zero],
            schema=pa.schema(valid_var.type, metadata=ext_meta),
        )
        with pytest.raises(stury.SturyError, match="top-level arrow.parquet.variant"):
            stury.sql(top_batch, "select * from _")


def test_qualname_guard_wrap_handler_gc_and_dict_last_hooks() -> None:
    import weakref
    from stury.models import _local_scope_prefix

    assert _local_scope_prefix(types.SimpleNamespace(__qualname__=123)) is None  # type: ignore[arg-type]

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
                assert handler(v) == handler(v)
                return handler(v)

        assert WrapCycle.model_validate({"x": 42}).x == 42

    _make_cycle_model()
    gc.collect()
    assert box_ref[0]() is None

    seen_direct: list[int] = []
    ScoredDirect = _make_tracked_v_model(seen_direct, "last")

    class DirectBagLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        items: dict[str, ScoredDirect]  # type: ignore[valid-type]

    assert DirectBagLast.model_validate_json(b'{"items": {"a": {"v": 1}, "a": {"v": 2}}}').items["a"].v == 2
    assert seen_direct == [2]


def test_deferred_hooks_duplicates_and_chained_wrap_gc() -> None:
    import weakref

    # 1. Frame::Struct nested hooks under duplicate_keys="last" and AliasChoices (duplicate_keys="first").
    seen_last: list[int] = []
    InnerLast = _make_tracked_v_model(seen_last)

    class OuterLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        item: InnerLast  # type: ignore[valid-type]
        items: list[InnerLast] = Field(default_factory=list)  # type: ignore[valid-type]

    out_last = OuterLast.model_validate_json(
        b'{"item": {"v": 1}, "item": {"v": 2}, "items": [{"v": 10}], "items": [{"v": 20}, {"v": 30}]}'
    )
    assert out_last.item.v == 2 and [it.v for it in out_last.items] == [20, 30] and seen_last == [2, 20, 30]

    seen_last.clear()
    assert OuterLast.model_validate_json(b'{"item": {"v": "bad"}, "item": 99, "item": {"v": 7}}').item.v == 7
    assert seen_last == [7]

    seen_alias: list[int] = []
    InnerAlias = _make_tracked_v_model(seen_alias)

    class OuterAlias(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        item: InnerAlias = Field(validation_alias=AliasChoices("primary", "fallback"))  # type: ignore[valid-type]
        items: list[InnerAlias] = Field(default_factory=list, validation_alias=AliasChoices("primary_list", "fallback_list"))  # type: ignore[valid-type]

    for payload, want_item, want_list in (
        (b'{"fallback": {"v": 1}, "primary": {"v": 2}, "fallback_list": [{"v": 10}], "primary_list": [{"v": 20}]}', 2, [20]),
        (b'{"primary": {"v": 3}, "fallback": {"v": 4}, "primary_list": [{"v": 30}], "fallback_list": [{"v": 40}]}', 3, [30]),
    ):
        seen_alias.clear()
        oa = OuterAlias.model_validate_json(payload)
        assert oa.item.v == want_item and [it.v for it in oa.items] == want_list and seen_alias == [want_item, *want_list]

    # 2. Frame::Dict defer_last edge cases: scalar->container, container->scalar, invalid->valid, cyclic model.
    seen_dict_edge: list[int] = []
    HookedVal = _make_tracked_v_model(seen_dict_edge)

    class DictEdge(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        m: dict[str, HookedVal]  # type: ignore[valid-type]

    de1 = DictEdge.model_validate_json(b'{"m": {"a": 123, "a": {"v": 1}, "b": {"v": "bad"}, "b": {"v": 2}}}')
    assert (de1.m["a"].v, de1.m["b"].v) == (1, 2) and seen_dict_edge == [1, 2]

    seen_dict_edge.clear()
    _assert_raises_val(lambda: DictEdge.model_validate_json(b'{"m": {"a": {"v": 99}, "a": 123}}'))
    assert seen_dict_edge == []

    class DictUnionEdge(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        m: dict[str, Union[HookedVal, int]]  # type: ignore[valid-type]

    de2 = DictUnionEdge.model_validate_json(b'{"m": {"a": {"v": 5}, "a": 42, "b": 7, "b": {"v": 8}}}')
    assert de2.m["a"] == 42 and isinstance(de2.m["b"], HookedVal) and de2.m["b"].v == 8 and seen_dict_edge == [8]

    seen_cyc: list[int] = []

    class TreeNode(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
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
    assert (root.v, root.children["c"].v, root.children["c"].children["g"].v) == (1, 3, 5) and seen_cyc == [1, 3, 5]

    # 3. Chained (>= 2) wrap validators forming a cycle through WrapStep::Hook::next are collected by GC.
    class _WrapBox:
        pass

    box_refs: list[weakref.ReferenceType[_WrapBox]] = []

    def _make_chained_wrap_cycle() -> None:
        b1, b2 = _WrapBox(), _WrapBox()
        box_refs.extend((weakref.ref(b1), weakref.ref(b2)))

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

        assert ChainedWrap.model_validate({"x": 5}).x == 11

    _make_chained_wrap_cycle()
    gc.collect()
    assert box_refs[0]() is None and box_refs[1]() is None


def test_dataclass_factory_alias_and_hook_reachability() -> None:
    # 1. dataclass __post_init__ and default_factory deferral under duplicate_keys="last" and AliasChoices.
    post_init_log: list[int] = []
    factory_log: list[str] = []

    @dataclasses.dataclass
    class HookedDC:
        v: int

        def __post_init__(self) -> None:
            post_init_log.append(self.v)

    class FactoryInner(Model):
        v: int
        tag: str = Field(default_factory=lambda: (factory_log.append("made") or f"t{len(factory_log)}"))

    class StructLastDefer(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        dc: HookedDC
        fi: FactoryInner

    class DictLastDefer(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        dcs: dict[str, HookedDC]
        fis: dict[str, FactoryInner]

    class AliasDefer(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        dc: HookedDC = Field(validation_alias=AliasChoices("dc_hi", "dc_lo"))
        fi: FactoryInner = Field(validation_alias=AliasChoices("fi_hi", "fi_lo"))

    sl = StructLastDefer.model_validate_json(b'{"dc": {"v": 1}, "dc": {"v": 2}, "fi": {"v": 10}, "fi": {"v": 20}}')
    assert (sl.dc.v, sl.fi.v, sl.fi.tag) == (2, 20, "t1") and post_init_log == [2] and factory_log == ["made"]

    post_init_log.clear()
    factory_log.clear()
    dl = DictLastDefer.model_validate_json(b'{"dcs": {"k": {"v": 3}, "k": {"v": 4}}, "fis": {"k": {"v": 30}, "k": {"v": 40}}}')
    assert (dl.dcs["k"].v, dl.fis["k"].v, dl.fis["k"].tag) == (4, 40, "t1") and post_init_log == [4] and factory_log == ["made"]

    post_init_log.clear()
    factory_log.clear()
    ad = AliasDefer.model_validate_json(b'{"dc_lo": {"v": 5}, "dc_hi": {"v": 6}, "fi_lo": {"v": 50}, "fi_hi": {"v": 60}}')
    assert (ad.dc.v, ad.fi.v, ad.fi.tag) == (6, 60, "t1") and post_init_log == [6] and factory_log == ["made"]

    # 2. AliasChoices under duplicate_keys="refuse" & populate_by_name=True under duplicate_keys="first".
    class AliasRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        x: int = Field(validation_alias=AliasChoices("primary", "fallback"))

    assert AliasRefuse.model_validate_json(b'{"primary": 1}').x == 1
    assert AliasRefuse.model_validate_json(b'{"fallback": 2}').x == 2
    _assert_dup_err((lambda: AliasRefuse.model_validate_json(b'{"primary": 1, "primary": 2}'),), ("x",))
    _assert_dup_err((lambda: AliasRefuse.model_validate_json(b'{"primary": 1, "fallback": 2, "fallback": 3}'),), ("x",))

    pop_log: list[int] = []
    InnerPop = _make_tracked_v_model(pop_log)

    class PopByNameFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first", "populate_by_name": True}
        item: InnerPop = Field(validation_alias="aliased_item")  # type: ignore[valid-type]

    assert PopByNameFirst.model_validate_json(b'{"item": {"v": 1}, "aliased_item": {"v": 2}}').item.v == 2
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
        model_config: ConfigDict = {"duplicate_keys": "last"}
        choice: Annotated[Union[KindA, KindB], Field(discriminator="kind")]
        pair: tuple[AfterValidated, int]

    rc = ReachContainer.model_validate_json(
        b'{"choice": {"kind": "a", "item": {"v": 1}}, "choice": {"kind": "a", "item": {"v": 2}}, '
        b'"pair": [{"v": 10}, 99], "pair": [{"v": 20}, 100]}'
    )
    assert isinstance(rc.choice, KindA) and rc.choice.item.v == 2 and rc.pair[0].v == 20 and rc.pair[1] == 100
    assert mv_log == [2, 20]


def test_dtd_autodetect_dict_errs_dup_override_dump_gc_and_missing_factory() -> None:
    import weakref

    # 1. compile_schema(src) (format=None) auto-detecting XmlDtd (<!ELEMENT / <!DOCTYPE).
    dtd_elem = b'\xef\xbb\xbf<?xml version="1.0"?><!-- lead -->\n<!ELEMENT root (item+)><!ELEMENT item (#PCDATA)>'
    assert stury.compile_schema(dtd_elem).check(b"<root><item>ok</item></root>", format="xml")
    assert stury.compile_schema(b"<!-- c -->\n<!DOCTYPE root [<!ELEMENT root (#PCDATA)>]>") is not None

    # 2. Frame::Dict entry with BOTH invalid key and invalid value reports errors for both.
    HookedVal = _make_tracked_v_model([])
    with pytest.raises(SturyValidationError) as exc_dict:
        TypeAdapter(dict[int, HookedVal]).validate_json(b'{"bad_key": {"v": "bad"}}')  # type: ignore[valid-type]
    err_locs = [tuple(e["loc"]) for e in exc_dict.value.errors()]
    assert len(err_locs) == 2 and ("bad_key",) in err_locs and ("bad_key", "v") in err_locs

    # 3. options={"duplicates": "last"} overriding model_config={"duplicate_keys": "first"}.
    hook_calls: list[int] = []
    factory_calls: list[int] = []

    class HookedWithFactory(Model):
        v: int
        tag: str = Field(default_factory=lambda: (factory_calls.append(1) or f"t{len(factory_calls)}"))

        @field_validator("v")
        @classmethod
        def _track(cls, v: int) -> int:
            hook_calls.append(v)
            return v

    class FirstConfigured(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        item: HookedWithFactory
        items: dict[str, HookedWithFactory]

    res = FirstConfigured.model_validate_bytes(
        b'{"item": {"v": 1}, "item": {"v": 2}, "items": {"a": {"v": 10}, "a": {"v": 20}}}',
        "json",
        options={"duplicates": "last"},
    )
    assert res.item.v == 2 and res.items["a"].v == 20 and hook_calls == [2, 20] and len(factory_calls) == 2

    hook_calls.clear()
    factory_calls.clear()
    root_res = TypeAdapter(dict[str, HookedWithFactory]).validate_bytes(
        b'{"k": {"v": 5}, "k": {"v": 6}}', "json", options={"duplicates": "last"}
    )
    assert root_res["k"].v == 6 and hook_calls == [6] and len(factory_calls) == 1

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

    # 5. fill_struct_defaults skips default_factory when a required field is missing.
    fact_runs: list[str] = []

    class ModelA(Model):
        req_a: int
        extra_a: list[int] = Field(default_factory=lambda: (fact_runs.append("a") or [1]))

    class ModelB(Model):
        req_b: str
        extra_b: list[str] = Field(default_factory=lambda: (fact_runs.append("b") or ["ok"]))

    _assert_val_err(lambda: ModelA.model_validate_json(b"{}"), [(("req_a",), "missing")])
    assert fact_runs == []

    u_res = TypeAdapter(Union[ModelA, ModelB]).validate_json(b'{"req_b": "hello"}')
    assert isinstance(u_res, ModelB) and u_res.req_b == "hello" and u_res.extra_b == ["ok"] and fact_runs == ["b"]


def test_dict_key_and_value_errors_unified() -> None:
    class PlainModel(Model):
        v: int

    HookedVal = _make_tracked_v_model([])

    for fn in (
        lambda: TypeAdapter(dict[int, PlainModel]).validate_json(b'{"bad_key": {"v": "bad"}}'),
        lambda: TypeAdapter(dict[int, HookedVal]).validate_bytes(  # type: ignore[valid-type]
            b'{"bad_key": {"v": "bad"}}', "json", options={"duplicates": "first"}
        ),
    ):
        with pytest.raises(SturyValidationError) as exc:
            fn()
        locs = [tuple(e["loc"]) for e in exc.value.errors()]
        assert len(locs) == 2 and ("bad_key",) in locs and ("bad_key", "v") in locs

    for val_tp, expected_types in ((int, ["int_type", "int_type"]), (str, ["int_type", "string_type"])):
        with pytest.raises(SturyValidationError) as exc:
            TypeAdapter(dict[int, val_tp]).validate_json(b'{"bad_key": [1, 2]}')  # type: ignore[valid-type]
        errs = exc.value.errors()
        assert len(errs) == 2 and all(tuple(e["loc"]) == ("bad_key",) for e in errs)
        assert sorted(e["type"] for e in errs) == sorted(expected_types)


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
    def _meta_cls(dup: Literal["last", "first"], *, direct: bool = False) -> type[Model]:
        if direct:
            class _DirectMeta(Model):
                model_config: ConfigDict = {"duplicate_keys": dup}
                meta: dict[str, int]
                x: int = Field(validation_alias=AliasPath("meta", "x"))
                y: int = Field(default=0, validation_alias=AliasPath("meta", "y"))
            return _DirectMeta

        class _Meta(Model):
            model_config: ConfigDict = {"duplicate_keys": dup}
            x: int = Field(validation_alias=AliasPath("meta", "x"))
            y: int = Field(default=0, validation_alias=AliasPath("meta", "y"))
        return _Meta

    MetaLast, MetaFirst = _meta_cls("last"), _meta_cls("first")
    DirectAndAliasLast, DirectAndAliasFirst = _meta_cls("last", direct=True), _meta_cls("first", direct=True)

    # DemandSink JSON + TreeTape YAML + CapturedVal Union + Python dict parity.
    for cls, ok_j, ok_y, miss_j, miss_y, want_x in (
        (MetaLast, b'{"meta": {"x": 1, "y": 99}, "meta": {"x": 2}}', b"meta:\n  x: 1\n  y: 99\nmeta:\n  x: 2\n", b'{"meta": {"x": 1}, "meta": {}}', b"meta:\n  x: 1\nmeta: {}\n", 2),
        (MetaFirst, b'{"meta": {"x": 1}, "meta": {"x": 2, "y": 99}}', b"meta:\n  x: 1\nmeta:\n  x: 2\n  y: 99\n", b'{"meta": {}, "meta": {"x": 2}}', b"meta: {}\nmeta:\n  x: 2\n", 1),
    ):
        for r in (cls.model_validate_json(ok_j), cls.model_validate_bytes(ok_y, "yaml"), cls.model_validate({"meta": {"x": want_x}})):
            assert (r.x, r.y) == (want_x, 0)
        for fn in (
            lambda c=cls, j=miss_j: c.model_validate_json(j),
            lambda c=cls, y=miss_y: c.model_validate_bytes(y, "yaml"),
            lambda c=cls: c.model_validate({"meta": {}}),
        ):
            _assert_val_err(fn, [(("x",), "missing")])
        ta = TypeAdapter(Union[cls, int])  # type: ignore[valid-type]
        u = ta.validate_json(ok_j)
        assert isinstance(u, cls) and (u.x, u.y) == (want_x, 0)
        _assert_raises_val(lambda t=ta, j=miss_j: t.validate_json(j))

    da_last = DirectAndAliasLast.model_validate_json(b'{"meta": {"x": 1, "y": 99}, "meta": {"x": 2}}')
    assert da_last.meta == {"x": 2} and (da_last.x, da_last.y) == (2, 0)
    _assert_val_err(lambda: DirectAndAliasFirst.model_validate_json(b'{"meta": {}, "meta": {"x": 2}}'), [(("x",), "missing")])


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

    assert LastScalar.model_validate_json(b'{"x": [1, 2], "x": 42}').x == 42
    assert LastScalar.model_validate_json(b'{"x": {"k": 1}, "x": 42}').x == 42
    _assert_val_err(lambda: LastScalar.model_validate_json(b'{"x": [1, 2]}'), [(("x",), "int_type")])
    _assert_val_err(lambda: TypeAdapter(list[int]).validate_json(b"[[1, 2], 3]"), [((0,), "int_type")])

    class KnownKey(Model):
        a: int

    class RefuseKey(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        a: int

    class ForbidKey(Model):
        model_config: ConfigDict = {"extra": "forbid"}
        a: int

    class AllowKey(Model):
        model_config: ConfigDict = {"extra": "allow"}
        a: int

    class AllowFirstKey(Model):
        model_config: ConfigDict = {"extra": "allow", "duplicate_keys": "first"}
        a: int

    assert KnownKey.model_validate_json(b'{"\\u0061": 1}').a == 1
    _assert_val_err(lambda: RefuseKey.model_validate_json(b'{"a": 1, "\\u0061": 2}'), [(("a",), "duplicate_key")])
    _assert_val_err(lambda: RefuseKey.model_validate_json(b'{"a": 1, "\\u007a": 2, "z": 3}'), [(("z",), "duplicate_key")])
    _assert_val_err(lambda: ForbidKey.model_validate_json(b'{"a": 1, "\\u0062": 2}'), [(("b",), "extra_forbidden")])
    assert AllowKey.model_validate_json(b'{"\\u0061": 1, "\\u0062": 2}').model_dump() == {"a": 1, "b": 2}
    assert AllowFirstKey.model_validate_json(b'{"\\u0061": 1, "\\u0062": 2, "b": 99}').model_dump() == {"a": 1, "b": 2}


def test_dict_min_length_uses_seen_entry_count() -> None:
    class DictMinLen(Model):
        m: dict[str, int] = Field(min_length=2)

    for fn in (
        lambda: DictMinLen.model_validate_json(b'{"m": {"a": "bad", "b": 2}}'),
        lambda: DictMinLen.model_validate_bytes(b"m:\n  a: bad\n  b: 2\n", "yaml"),
        lambda: DictMinLen.model_validate({"m": {"a": "bad", "b": 2}}),
    ):
        with pytest.raises(SturyValidationError) as exc:
            fn()
        errs = exc.value.errors()
        assert len(errs) == 1 and tuple(errs[0]["loc"]) == ("m", "a") and errs[0]["type"] != "too_short"

    for fn in (
        lambda: DictMinLen.model_validate_json(b'{"m": {"a": 1}}'),
        lambda: DictMinLen.model_validate_bytes(b"m:\n  a: 1\n", "yaml"),
        lambda: DictMinLen.model_validate({"m": {"a": 1}}),
    ):
        _assert_val_err(fn, [(("m",), "too_short")])


def test_deep_struct_alias_depth_parity_yaml_merge_and_coerced_dict_len() -> None:
    # 1. ~10k-deep nesting inside a Model struct field and AliasPath via JSON array & json5
    #    must never stack-overflow (zero recursive clone; iterative Drop).
    class DeepField(Model):
        payload: Any

    class DeepAlias(Model):
        x: Any = Field(validation_alias=AliasPath("wrap", "inner"))

    class DeepAliasSibling(Model):
        x: int = Field(validation_alias=AliasPath("wrap", "x"))

    deep_arr = b"[" * 9_990 + b"]" * 9_990
    for cls, payload in (
        (DeepField, b'{"payload":' + deep_arr + b"}"),
        (DeepAlias, b'{"wrap":{"inner":' + deep_arr + b"}}"),
    ):
        _assert_limit_err(
            lambda c=cls, p=payload: c.model_validate_many(b"[" + p + b"]", format="json"),
            lambda c=cls, p=payload: c.model_validate_bytes(p, format="json5"),
        )
    deep_sibling_obj = b'{"wrap":{"deep":' + deep_arr + b',"x":42}}'
    sib_many = DeepAliasSibling.model_validate_many(b"[" + deep_sibling_obj + b"]", format="json")
    assert len(sib_many) == 1 and sib_many[0].x == 42
    assert DeepAliasSibling.model_validate_bytes(deep_sibling_obj, format="json5").x == 42

    # 2. Recursive Models hit MAX_MODEL_DEPTH with exact parity across Python/JSON/JSON5/JSON-array.
    class PureChainNoDef(Model):
        children: list[PureChainNoDef]

    class PureChain(Model):
        children: list[PureChain] = Field(default_factory=list)

    class PureChainVal(Model):
        v: int = 0
        children: list[PureChainVal] = Field(default_factory=list)

    class WrapChain(Model):
        children: list[WrapChain] = Field(default_factory=list)

        @model_validator(mode="wrap")
        @classmethod
        def _wrap(cls, v: Any, handler: Any) -> Any:
            return handler(v)

    class WrapChainNoDef(Model):
        children: list[WrapChainNoDef]

        @model_validator(mode="wrap")
        @classmethod
        def _wrap(cls, v: Any, handler: Any) -> Any:
            return handler(v)

    for rec_cls in (PureChainNoDef, PureChain, PureChainVal, WrapChain, WrapChainNoDef):
        rec_cls.model_rebuild(_types_namespace={rec_cls.__name__: rec_cls})

    _assert_depth_parity(PureChainNoDef, {"children": []}, b'{"children":[]}', 255, 256, extra_fail_depths=(600,))
    _assert_depth_parity(PureChain, {}, b"{}", 256, 257, extra_fail_depths=(600,))
    _assert_depth_parity(PureChainVal, {"v": 1}, b'{"v":1}', 255, 256, check_many=False)
    _assert_depth_parity(WrapChain, {}, b"{}", 256, 257)
    _assert_depth_parity(WrapChainNoDef, {"children": []}, b'{"children":[]}', 255, 256)

    def _make_chain_yaml(depth: int) -> bytes:
        return ("".join(f"children:\n{'  ' * i}- " for i in range(depth)) + "{}\n").encode()

    assert PureChain.model_validate_bytes(_make_chain_yaml(40), "yaml") is not None
    with pytest.raises(stury.SturyError):
        PureChain.model_validate_bytes(_make_chain_yaml(257), "yaml")

    # 2b-d. Enclosing Struct/List frames (400 deep) + nested Capture (`Any`, `extra="allow"`, `@field_validator(before)`).
    class ChainWithAny(Model):
        children: list[ChainWithAny]
        extra_any: Any = None

    class ChainWithExtra(Model):
        model_config: ConfigDict = {"extra": "allow"}
        children: list[ChainWithExtra] = Field(default_factory=list)

    class ChainWithBeforeField(Model):
        children: list[ChainWithBeforeField] = Field(default_factory=list)
        payload: Any = None

        @field_validator("payload", mode="before")
        @classmethod
        def _pass(cls, v: Any) -> Any:
            return v

    for rec_cls in (ChainWithAny, ChainWithExtra, ChainWithBeforeField):
        rec_cls.model_rebuild(_types_namespace={rec_cls.__name__: rec_cls})

    def _make_nested_arr_json(prefix: bytes, arr_depth: int, inner_scalar: bytes = b"") -> bytes:
        return (
            b'{"children":[' * 200
            + prefix
            + b"[" * arr_depth
            + inner_scalar
            + b"]" * arr_depth
            + b"}"
            + b"]}" * 200
        )

    for cls, prefix, check_many, bad_cases in (
        (ChainWithAny, b'{"children":[],"extra_any":', True, ((113, b""), (112, b"1"), (120, b""))),
        (ChainWithExtra, b'{"ext":', True, ((113, b""), (112, b"1"), (120, b""))),
        (ChainWithBeforeField, b'{"payload":', False, ((113, b""),)),
    ):
        ok_b = _make_nested_arr_json(prefix, 112)
        assert cls.model_validate_json(ok_b) is not None
        assert cls.model_validate_bytes(ok_b, "json5") is not None
        if check_many:
            assert len(cls.model_validate_many(b"[" + ok_b + b"]", "json")) == 1
        for d, sc in bad_cases:
            bad_b = _make_nested_arr_json(prefix, d, sc)
            fns: list[Callable[[], Any]] = [
                lambda c=cls, b=bad_b: c.model_validate_json(b),
                lambda c=cls, b=bad_b: c.model_validate_bytes(b, "json5"),
            ]
            if check_many:
                fns.append(lambda c=cls, b=bad_b: c.model_validate_many(b"[" + b + b"]", "json"))
            _assert_limit_err(*fns)

    _assert_depth_parity(ChainWithExtra, {"ext": 1}, b'{"ext":1}', 255, 256)

    # 3. YAML `<<` merge anchor + mixed nested structs, mixed Union, and struct-free dict duplicates.
    yaml_merge_dup = b"base: &b\n  x: 1\n  x: 2\n<<: *b\n"

    class MergeLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        x: int

    class MergeFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        x: int

    assert MergeLast.model_validate_bytes(yaml_merge_dup, "yaml").x == 2
    assert MergeFirst.model_validate_bytes(yaml_merge_dup, "yaml").x == 1
    assert MergeFirst.model_validate_bytes(yaml_merge_dup, "yaml", options={"duplicates": "last"}).x == 2
    assert MergeLast.model_validate_bytes(yaml_merge_dup, "yaml", options={"duplicates": "first"}).x == 1

    class InnerLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        x: int

    class OuterFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        a: int
        inner: InnerLast

    mixed_nested_yaml = b"a: 1\na: 2\ninner:\n  x: 10\n  x: 20\n"
    mixed_nested_json = b'{"a": 1, "a": 2, "inner": {"x": 10, "x": 20}}'
    for r in (
        OuterFirst.model_validate_bytes(mixed_nested_yaml, "yaml"),
        OuterFirst.model_validate_json(mixed_nested_json),
    ):
        assert (r.a, r.inner.x) == (1, 20)
    for dup_opt, want in (("first", (1, 10)), ("last", (2, 20))):
        r = OuterFirst.model_validate_bytes(mixed_nested_yaml, "yaml", options={"duplicates": dup_opt})
        assert (r.a, r.inner.x) == want
    with pytest.raises(SturyValidationError) as exc_mn_ref:
        OuterFirst.model_validate_bytes(mixed_nested_yaml, "yaml", options={"duplicates": "refuse"})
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
    uf_yaml, ul_yaml = b"kind: first\nx: 1\nx: 2\n", b"kind: last\nx: 1\nx: 2\n"
    uf_res, ul_res = ta_mix_union.validate_bytes(uf_yaml, "yaml"), ta_mix_union.validate_bytes(ul_yaml, "yaml")
    assert isinstance(uf_res, UnionFirst) and uf_res.x == 1
    assert isinstance(ul_res, UnionLast) and ul_res.x == 2
    assert ta_mix_union.validate_json(b'{"kind": "first", "x": 1, "x": 2}').x == 1
    assert ta_mix_union.validate_json(b'{"kind": "last", "x": 1, "x": 2}').x == 2
    assert ta_mix_union.validate_bytes(uf_yaml, "yaml", options={"duplicates": "last"}).x == 2
    assert ta_mix_union.validate_bytes(ul_yaml, "yaml", options={"duplicates": "first"}).x == 1

    ta_dict_int = TypeAdapter(dict[str, int])
    dup_dict_yaml = b"a: 1\na: 2\n"
    assert ta_dict_int.validate_bytes(dup_dict_yaml, "yaml") == {"a": 2}
    assert ta_dict_int.validate_bytes(dup_dict_yaml, "yaml", options={"duplicates": "first"}) == {"a": 1}
    assert ta_dict_int.validate_bytes(dup_dict_yaml, "yaml", options={"duplicates": "last"}) == {"a": 2}
    _assert_dup_err(
        (lambda: ta_dict_int.validate_bytes(dup_dict_yaml, "yaml", options={"duplicates": "refuse"}),),
        ("a",),
    )

    ta_dict_any = TypeAdapter(dict[str, Any])
    assert ta_dict_any.validate_bytes(yaml_merge_dup, "yaml")["x"] == 2
    assert ta_dict_any.validate_bytes(yaml_merge_dup, "yaml", options={"duplicates": "first"})["x"] == 1

    # 4. AliasPath duplicate prefix keys + shared direct-field (AliasChoices) & AliasPath prefix.
    class MetaRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        x: int = Field(validation_alias=AliasPath("meta", "x"))

    for payload_j, payload_y, loc in (
        (b'{"meta": {"x": 1}, "meta": {"x": 2}}', b"meta:\n  x: 1\nmeta:\n  x: 2\n", ("meta",)),
        (b'{"meta": {"x": 1, "x": 2}}', b"meta:\n  x: 1\n  x: 2\n", ("x",)),
    ):
        for fn in (
            lambda pj=payload_j: MetaRefuse.model_validate_json(pj),
            lambda py=payload_y: MetaRefuse.model_validate_bytes(py, "yaml"),
        ):
            with pytest.raises(SturyValidationError) as exc_p:
                fn()
            assert any(e["type"] == "duplicate_key" and tuple(e["loc"]) == loc for e in exc_p.value.errors())

    class SharedAliasChoiceFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        meta: dict[str, int] = Field(validation_alias=AliasChoices("primary_meta", "meta"))
        x: int = Field(validation_alias=AliasPath("meta", "x"))

    class SharedAliasChoiceLast(Model):
        model_config: ConfigDict = {"duplicate_keys": "last"}
        meta: dict[str, int] = Field(validation_alias=AliasChoices("primary_meta", "meta"))
        x: int = Field(validation_alias=AliasPath("meta", "x"))

    for cls in (SharedAliasChoiceFirst, SharedAliasChoiceLast):
        for pj, py in (
            (b'{"primary_meta": {"x": 100}, "meta": {"x": 2}}', b"primary_meta:\n  x: 100\nmeta:\n  x: 2\n"),
            (b'{"meta": {"x": 2}, "primary_meta": {"x": 100}}', b"meta:\n  x: 2\nprimary_meta:\n  x: 100\n"),
        ):
            for r in (cls.model_validate_json(pj), cls.model_validate_bytes(py, "yaml")):
                assert r.meta == {"x": 100} and r.x == 2

    dup_shared_json = b'{"primary_meta": {"x": 100}, "meta": {"x": 2}, "meta": {"x": 3}}'
    dup_shared_yaml = b"primary_meta:\n  x: 100\nmeta:\n  x: 2\nmeta:\n  x: 3\n"
    for cls, want_x in ((SharedAliasChoiceFirst, 2), (SharedAliasChoiceLast, 3)):
        for r in (cls.model_validate_json(dup_shared_json), cls.model_validate_bytes(dup_shared_yaml, "yaml")):
            assert r.meta == {"x": 100} and r.x == want_x

    # 5. dict[int, str] min_length/max_length with coerced key collisions {"01": "a", "1": "b"}.
    class CoercedMinDict(Model):
        m: dict[int, str] = Field(min_length=2)

    class CoercedMaxDict(Model):
        m: dict[int, str] = Field(max_length=1)

    class CoercedMinIntDict(Model):
        m: dict[int, int] = Field(min_length=2)

    for fn in (
        lambda: CoercedMinDict.model_validate_json(b'{"m": {"01": "a", "1": "b"}}'),
        lambda: CoercedMinDict.model_validate({"m": {"01": "a", "1": "b"}}),
        lambda: CoercedMinDict.model_validate_bytes(b'm:\n  "01": a\n  "1": b\n', "yaml"),
    ):
        _assert_val_err(fn, [(("m",), "too_short")])

    for res in (
        CoercedMaxDict.model_validate_json(b'{"m": {"01": "a", "1": "b"}}'),
        CoercedMaxDict.model_validate({"m": {"01": "a", "1": "b"}}),
        CoercedMaxDict.model_validate_bytes(b'm:\n  "01": a\n  "1": b\n', "yaml"),
    ):
        assert res.m == {1: "b"}

    for fn in (
        lambda: CoercedMinIntDict.model_validate_json(b'{"m": {"01": "bad", "1": 2}}'),
        lambda: CoercedMinIntDict.model_validate({"m": {"01": "bad", "1": 2}}),
        lambda: CoercedMinIntDict.model_validate_bytes(b'm:\n  "01": bad\n  "1": 2\n', "yaml"),
    ):
        with pytest.raises(SturyValidationError) as exc_cinv:
            fn()
        errs = exc_cinv.value.errors()
        assert len(errs) == 1 and tuple(errs[0]["loc"]) == ("m", "01") and errs[0]["type"] != "too_short"


def test_any_extra_duplicates_passthrough_enum_set_dataclass_and_wrap_depth() -> None:
    # 1. PlanNode::Any and extra="allow" honor duplicate_keys="first" and "refuse" across JSON & YAML.
    ta_any, ta_dict_any = TypeAdapter(Any), TypeAdapter(dict[str, Any])

    class ExtraAllowRefuse(Model):
        model_config: ConfigDict = {"extra": "allow", "duplicate_keys": "refuse"}

    class ExtraAllowFirst(Model):
        model_config: ConfigDict = {"extra": "allow", "duplicate_keys": "first"}

    class AnyFieldRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        payload: Any

    class AnyFieldFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        payload: Any

    refuse_opt = {"duplicates": "refuse"}
    first_opt = {"duplicates": "first"}
    for fns, loc in (
        (
            (
                lambda: ta_any.validate_bytes(b'{"x": 1, "x": 2}', "json", options=refuse_opt),
                lambda: ta_any.validate_bytes(b"x: 1\nx: 2\n", "yaml", options=refuse_opt),
            ),
            ("x",),
        ),
        (
            (
                lambda: ta_any.validate_bytes(b'{"a": [{"x": 1, "x": 2}]}', "json", options=refuse_opt),
                lambda: ta_any.validate_bytes(b"a:\n  - x: 1\n    x: 2\n", "yaml", options=refuse_opt),
            ),
            ("a", 0, "x"),
        ),
        (
            (
                lambda: ta_dict_any.validate_bytes(b'{"a": {"x": 1, "x": 2}}', "json", options=refuse_opt),
                lambda: ta_dict_any.validate_bytes(b"a:\n  x: 1\n  x: 2\n", "yaml", options=refuse_opt),
            ),
            ("a", "x"),
        ),
        (
            (
                lambda: ExtraAllowRefuse.model_validate_json(b'{"ext": {"x": 1, "x": 2}}'),
                lambda: ExtraAllowRefuse.model_validate_bytes(b"ext:\n  x: 1\n  x: 2\n", "yaml"),
            ),
            ("ext", "x"),
        ),
        (
            (
                lambda: AnyFieldRefuse.model_validate_json(b'{"payload": {"x": 1, "x": 2}}'),
                lambda: AnyFieldRefuse.model_validate_bytes(b"payload:\n  x: 1\n  x: 2\n", "yaml"),
            ),
            ("payload", "x"),
        ),
    ):
        _assert_dup_err(fns, loc)

    assert ta_any.validate_bytes(b'{"x": 1, "x": 2}', "json", options=first_opt) == {"x": 1}
    assert ta_any.validate_bytes(b"x: 1\nx: 2\n", "yaml", options=first_opt) == {"x": 1}
    assert ta_dict_any.validate_bytes(b'{"a": {"x": 1, "x": 2}}', "json", options=first_opt) == {"a": {"x": 1}}
    assert ta_dict_any.validate_bytes(b"a:\n  x: 1\n  x: 2\n", "yaml", options=first_opt) == {"a": {"x": 1}}
    assert ExtraAllowFirst.model_validate_json(b'{"ext": {"x": 1, "x": 2}}').model_dump() == {"ext": {"x": 1}}
    assert ExtraAllowFirst.model_validate_bytes(b"ext:\n  x: 1\n  x: 2\n", "yaml").model_dump() == {"ext": {"x": 1}}
    assert AnyFieldFirst.model_validate_json(b'{"payload": {"x": 1, "x": 2}}').payload == {"x": 1}
    assert AnyFieldFirst.model_validate_bytes(b"payload:\n  x: 1\n  x: 2\n", "yaml").payload == {"x": 1}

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

    w_it, b_it = WrapItem(x=5), BeforeItem(x=7)
    wrap_calls.clear()
    assert WrapItem.model_validate(w_it) is w_it and BoxWrap(item=w_it).item is w_it
    assert BeforeItem.model_validate(b_it) is b_it and BoxBefore(item=b_it).item is b_it
    assert wrap_calls == ["wrap", "after", "wrap", "after", "before", "before_after", "before", "before_after"]

    w_it.x = -1
    _assert_val_err(lambda: WrapItem.model_validate(w_it), [((), "value_error")])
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

    # 3. PlanNode::Enum propagates fatal exceptions (SturyLimitError from _missing_) verbatim.
    class FatalEnum(enum.Enum):
        OK = "ok"

        @classmethod
        def _missing_(cls, value: object) -> Any:
            if value == "boom":
                raise stury.SturyLimitError("enum limit exploded")
            return None

    ta_enum, ta_enum_union = TypeAdapter(FatalEnum), TypeAdapter(Union[FatalEnum, str])
    assert ta_enum.validate_python("ok") is FatalEnum.OK
    assert ta_enum_union.validate_python("other") == "other"
    for fn in (
        lambda: ta_enum.validate_python("boom"),
        lambda: ta_enum.validate_json(b'"boom"'),
        lambda: ta_enum_union.validate_python("boom"),
        lambda: ta_enum_union.validate_json(b'"boom"'),
    ):
        with pytest.raises(stury.SturyLimitError, match="enum limit exploded"):
            fn()

    # 4. set / frozenset min_length avoids spurious `too_short` on element error, catches dedup.
    class SetMinLen(Model):
        s: set[int] = Field(min_length=2)

    class FrozenSetMinLen(Model):
        s: frozenset[int] = Field(min_length=2)

    for cls in (SetMinLen, FrozenSetMinLen):
        for py_in, js_in, ym_in, want in (
            ({"s": [1, "bad"]}, b'{"s": [1, "bad"]}', b"s:\n  - 1\n  - bad\n", [(("s", 1), "int_type")]),
            ({"s": [1, 1]}, b'{"s": [1, 1]}', b"s:\n  - 1\n  - 1\n", [(("s",), "too_short")]),
        ):
            for fn in (
                lambda c=cls, p=py_in: c.model_validate(p),
                lambda c=cls, j=js_in: c.model_validate_json(j),
                lambda c=cls, y=ym_in: c.model_validate_bytes(y, "yaml"),
            ):
                _assert_val_err(fn, want)

    # 5. dataclass __post_init__ ValueError routed through handle_hook_err (incl. inside Union).
    @dataclasses.dataclass
    class Positive:
        x: int

        def __post_init__(self) -> None:
            if self.x <= 0:
                raise ValueError("x must be positive")

    class Fallback(Model):
        x: int

    ta_pos = TypeAdapter(Positive)
    _assert_val_err(lambda: ta_pos.validate_python({"x": -1}), [((), "value_error")])
    _assert_val_err(lambda: ta_pos.validate_json(b'{"x": -1}'), [((), "value_error")])
    ta_dc_union = TypeAdapter(Union[Positive, Fallback])
    pos_ok = ta_dc_union.validate_python({"x": 3})
    assert isinstance(pos_ok, Positive) and pos_ok.x == 3
    for fb in (ta_dc_union.validate_python({"x": -1}), ta_dc_union.validate_json(b'{"x": -1}')):
        assert isinstance(fb, Fallback) and fb.x == -1

    # 6. @field_validator(mode="wrap") depth parity & SmartUnion abort on SturyLimitError.
    class WrapFieldChain(Model):
        children: list[WrapFieldChain] = Field(default_factory=list)

        @field_validator("children", mode="wrap")
        @classmethod
        def _wrap_children(cls, v: Any, handler: Any) -> Any:
            return handler(v)

    WrapFieldChain.model_rebuild(_types_namespace={"WrapFieldChain": WrapFieldChain})
    _assert_depth_parity(WrapFieldChain, {}, b"{}", 256, 257, check_many=False)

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
        lambda: ta_limit_union.validate_python(_make_chain_py(257, {})),
        lambda: ta_limit_union.validate_json(_make_chain_json(257, b"{}")),
        lambda: ta_limit_union.validate_bytes(_make_chain_json(257, b"{}"), "json5"),
    ):
        fallback_hook_runs = 0
        _assert_limit_err(fn)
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

    class RequiredSub(Model):
        sub: InnerM

    for cls, py_in, json_in, expected_code in (
        (ContainerParity, {"i": [1]}, b'{"i": [1]}', "int_type"),
        (ContainerParity, {"s": {"a": 1}}, b'{"s": {"a": 1}}', "string_type"),
        (ContainerParity, {"lst": {"a": 1}}, b'{"lst": {"a": 1}}', "list_type"),
        (ContainerParity, {"st": {"a": 1}}, b'{"st": {"a": 1}}', "set_type"),
        (ContainerParity, {"fst": {"a": 1}}, b'{"fst": {"a": 1}}', "frozen_set_type"),
        (ContainerParity, {"tup": {"a": 1}}, b'{"tup": {"a": 1}}', "tuple_type"),
        (ContainerParity, {"dct": [1]}, b'{"dct": [1]}', "dict_type"),
        (RequiredSub, {"sub": [1]}, b'{"sub": [1]}', "model_type"),
    ):
        for fn in (lambda c=cls, p=py_in: c.model_validate(p), lambda c=cls, j=json_in: c.model_validate_json(j)):
            with pytest.raises(SturyValidationError) as exc_p:
                fn()
            assert exc_p.value.errors()[0]["type"] == expected_code


@pytest.mark.parametrize("hook_mode", ["before", "wrap", "plain"])
@pytest.mark.parametrize("hook_scope", ["model", "field"])
def test_validator_hooks_duplicate_key_policies(hook_scope: str, hook_mode: str) -> None:
    """`duplicate_keys="refuse" | "first" | "last"` (+ `options={"duplicates": ...}`) across
    `@model_validator` and `@field_validator` in `before`, `wrap`, and `plain` modes (JSON & YAML)."""
    hook_seen: list[Any] = []

    def _make_cls(dup_mode: Literal["refuse", "first", "last"]) -> type[Model]:
        cfg: ConfigDict = {"duplicate_keys": dup_mode}
        if hook_scope == "model":
            if hook_mode == "wrap":
                class _M(Model):
                    model_config: ConfigDict = cfg
                    a: int
                    nested: dict[str, int] = Field(default_factory=dict)

                    @model_validator(mode="wrap")
                    @classmethod
                    def _h(cls, v: Any, handler: Any) -> Any:
                        hook_seen.append(v)
                        return handler(v)
                return _M

            class _M2(Model):
                model_config: ConfigDict = cfg
                a: int
                nested: dict[str, int] = Field(default_factory=dict)

                @model_validator(mode=hook_mode)  # type: ignore[arg-type]
                @classmethod
                def _h(cls, v: Any) -> Any:
                    hook_seen.append(v)
                    return v
            return _M2

        if hook_mode == "wrap":
            class _F(Model):
                model_config: ConfigDict = cfg
                data: dict[str, int]

                @field_validator("data", mode="wrap")
                @classmethod
                def _h(cls, v: Any, handler: Any) -> Any:
                    hook_seen.append(v)
                    return handler(v)
            return _F

        class _F2(Model):
            model_config: ConfigDict = cfg
            data: dict[str, int]

            @field_validator("data", mode=hook_mode)  # type: ignore[arg-type]
            @classmethod
            def _h(cls, v: Any) -> Any:
                hook_seen.append(v)
                return v
        return _F2

    cls_ref, cls_first, cls_last = _make_cls("refuse"), _make_cls("first"), _make_cls("last")
    if hook_scope == "model":
        j_dup, y_dup, loc = b'{"a": 1, "a": 2}', b"a: 1\na: 2\n", ("a",)
        _assert_dup_err(
            (lambda: cls_ref.model_validate_json(j_dup), lambda: cls_ref.model_validate_bytes(y_dup, "yaml")),
            loc,
            hook_log=hook_seen,
        )
        if hook_mode != "plain":
            _assert_dup_err(
                (
                    lambda: cls_ref.model_validate_json(b'{"a": 1, "nested": {"k": 1, "k": 2}}'),
                    lambda: cls_ref.model_validate_bytes(b"a: 1\nnested:\n  k: 1\n  k: 2\n", "yaml"),
                ),
                ("nested", "k"),
                hook_log=hook_seen,
            )
            for r in (
                cls_first.model_validate_json(b'{"a": 1, "a": 2, "nested": {"k": 10, "k": 20}}'),
                cls_first.model_validate_bytes(b"a: 1\na: 2\nnested:\n  k: 10\n  k: 20\n", "yaml"),
            ):
                assert r.a == 1 and r.nested == {"k": 10}
        else:
            for fn in (lambda: cls_first.model_validate_json(j_dup), lambda: cls_first.model_validate_bytes(y_dup, "yaml")):
                hook_seen.clear()
                assert fn() == {"a": 1} and hook_seen == [{"a": 1}]
        _assert_dup_err(
            (
                lambda: cls_last.model_validate_bytes(j_dup, "json", options={"duplicates": "refuse"}),
                lambda: cls_last.model_validate_bytes(y_dup, "yaml", options={"duplicates": "refuse"}),
            ),
            loc,
            hook_log=hook_seen,
        )
        for fn in (
            lambda: cls_last.model_validate_bytes(j_dup, "json", options={"duplicates": "first"}),
            lambda: cls_last.model_validate_bytes(y_dup, "yaml", options={"duplicates": "first"}),
        ):
            hook_seen.clear()
            r = fn()
            if hook_mode == "plain":
                assert r == {"a": 1} and hook_seen == [{"a": 1}]
            else:
                assert r.a == 1
    else:
        j_dup, y_dup, loc = b'{"data": {"k": 1, "k": 2}}', b"data:\n  k: 1\n  k: 2\n", ("data", "k")
        _assert_dup_err(
            (lambda: cls_ref.model_validate_json(j_dup), lambda: cls_ref.model_validate_bytes(y_dup, "yaml")),
            loc,
            hook_log=hook_seen,
        )
        for fn in (lambda: cls_first.model_validate_json(j_dup), lambda: cls_first.model_validate_bytes(y_dup, "yaml")):
            hook_seen.clear()
            assert fn().data == {"k": 1}
            if hook_mode == "plain":
                assert hook_seen == [{"k": 1}]
        _assert_dup_err(
            (
                lambda: cls_last.model_validate_bytes(j_dup, "json", options={"duplicates": "refuse"}),
                lambda: cls_last.model_validate_bytes(y_dup, "yaml", options={"duplicates": "refuse"}),
            ),
            loc,
            hook_log=hook_seen,
        )
        for fn in (
            lambda: cls_last.model_validate_bytes(j_dup, "json", options={"duplicates": "first"}),
            lambda: cls_last.model_validate_bytes(y_dup, "yaml", options={"duplicates": "first"}),
        ):
            hook_seen.clear()
            assert fn().data == {"k": 1}
            if hook_mode == "plain":
                assert hook_seen == [{"k": 1}]


def test_nested_any_hooks_empty_stream_and_container_enum_duplicates() -> None:
    # 1. PlanNode::Any inside nested Inner(refuse|first|last) under Outer(last|refuse) across JSON & YAML.
    def _nested_any_pair(outer_dup: Literal["last", "refuse"], inner_dup: Literal["refuse", "first", "last"]) -> type[Model]:
        class _Inner(Model):
            model_config: ConfigDict = {"duplicate_keys": inner_dup}
            payload: Any

        class _Outer(Model):
            model_config: ConfigDict = {"duplicate_keys": outer_dup}
            top: Any = None
            inner: _Inner

        return _Outer

    OuterLastWithRefuse = _nested_any_pair("last", "refuse")
    OuterLastWithFirst = _nested_any_pair("last", "first")
    OuterRefuseWithLast = _nested_any_pair("refuse", "last")
    OuterRefuseWithFirst = _nested_any_pair("refuse", "first")

    both_j = b'{"top": {"y": 1, "y": 2}, "inner": {"payload": {"x": 1, "x": 2}}}'
    both_y = b"top:\n  y: 1\n  y: 2\ninner:\n  payload:\n    x: 1\n    x: 2\n"
    top_ok_j = b'{"top": {"y": 1}, "inner": {"payload": {"x": 1, "x": 2}}}'
    top_ok_y = b"top:\n  y: 1\ninner:\n  payload:\n    x: 1\n    x: 2\n"
    inner_ok_j = b'{"top": {"y": 1, "y": 2}, "inner": {"payload": {"x": 1}}}'
    inner_ok_y = b"top:\n  y: 1\n  y: 2\ninner:\n  payload:\n    x: 1\n"

    _assert_dup_err(
        (lambda: OuterLastWithRefuse.model_validate_json(both_j), lambda: OuterLastWithRefuse.model_validate_bytes(both_y, "yaml")),
        ("inner", "payload", "x"),
    )
    _assert_dup_err(
        (lambda: OuterRefuseWithLast.model_validate_json(both_j), lambda: OuterRefuseWithLast.model_validate_bytes(both_y, "yaml")),
        ("top", "y"),
    )
    _assert_dup_err(
        (
            lambda: OuterRefuseWithLast.model_validate_bytes(top_ok_j, "json", options={"duplicates": "refuse"}),
            lambda: OuterRefuseWithLast.model_validate_bytes(top_ok_y, "yaml", options={"duplicates": "refuse"}),
        ),
        ("inner", "payload", "x"),
    )
    for cls, pj, py, opts, want_top, want_inner in (
        (OuterLastWithRefuse, inner_ok_j, inner_ok_y, None, {"y": 2}, {"x": 1}),
        (OuterLastWithFirst, both_j, both_y, None, {"y": 2}, {"x": 1}),
        (OuterRefuseWithLast, top_ok_j, top_ok_y, None, {"y": 1}, {"x": 2}),
        (OuterRefuseWithFirst, top_ok_j, top_ok_y, None, {"y": 1}, {"x": 1}),
        (OuterLastWithRefuse, both_j, both_y, {"duplicates": "first"}, {"y": 1}, {"x": 1}),
    ):
        for r in (
            cls.model_validate_bytes(pj, "json", options=opts),
            cls.model_validate_bytes(py, "yaml", options=opts),
        ):
            assert r.top == want_top and r.inner.payload == want_inner

    # 2. iter_validate on an empty RecordBatchStream rejects options={"duplicates": "all"}.
    class StreamRow(Model):
        x: int

    empty_q = lambda: stury.query_arrow(b"x\n1\n", "SELECT x FROM input WHERE x < 0", format="csv")
    empty_stream = empty_q()
    assert isinstance(empty_stream, stury.RecordBatchStream)
    with pytest.raises(stury.SturyUnsupportedError, match="duplicates='all'"):
        list(StreamRow.iter_validate(empty_stream, options={"duplicates": "all"}))
    assert list(StreamRow.iter_validate(empty_q(), options={"duplicates": "first"})) == []

    # 3. Container-valued ListEnum / DictEnum (incl. _missing_ fatal errors & duplicate keys).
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
        _assert_val_err(fn, [((), "enum")])

    class ContainerEnumBox(Model):
        pair: ListEnum
        pairs: list[ListEnum] = Field(default_factory=list)
        by_name: dict[str, ListEnum] = Field(default_factory=dict)

    for res in (
        ContainerEnumBox.model_validate({"pair": [1, 2], "pairs": [[1, 2]], "by_name": {"p": [1, 2]}}),
        ContainerEnumBox.model_validate_json(b'{"pair": [1, 2], "pairs": [[1, 2]], "by_name": {"p": [1, 2]}}'),
        ContainerEnumBox.model_validate_bytes(b"pair:\n  - 1\n  - 2\npairs:\n  - [1, 2]\nby_name:\n  p: [1, 2]\n", "yaml"),
    ):
        assert res.pair is ListEnum.PAIR and res.pairs == [ListEnum.PAIR] and res.by_name == {"p": ListEnum.PAIR}

    for fn in (
        lambda: ta_list_enum.validate_python([9, 9]),
        lambda: ta_list_enum.validate_json(b"[9, 9]"),
        lambda: ta_list_enum.validate_bytes(b"- 9\n- 9\n", "yaml"),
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

    _assert_dup_err(
        (
            lambda: ta_dict_enum.validate_bytes(b'{"k": 1, "k": 2}', "json", options={"duplicates": "refuse"}),
            lambda: ta_dict_enum.validate_bytes(b"k: 1\nk: 2\n", "yaml", options={"duplicates": "refuse"}),
        ),
        ("k",),
    )
    for opt, want in (("first", DictEnum.FIRST), ("last", DictEnum.SECOND)):
        assert ta_dict_enum.validate_bytes(b'{"k": 1, "k": 2}', "json", options={"duplicates": opt}) is want
        assert ta_dict_enum.validate_bytes(b"k: 1\nk: 2\n", "yaml", options={"duplicates": opt}) is want

    class DictEnumModelRefuse(Model):
        model_config: ConfigDict = {"duplicate_keys": "refuse"}
        d: DictEnum

    class DictEnumModelFirst(Model):
        model_config: ConfigDict = {"duplicate_keys": "first"}
        d: DictEnum

    _assert_dup_err(
        (
            lambda: DictEnumModelRefuse.model_validate_json(b'{"d": {"k": 1, "k": 2}}'),
            lambda: DictEnumModelRefuse.model_validate_bytes(b"d:\n  k: 1\n  k: 2\n", "yaml"),
        ),
        ("d", "k"),
    )
    assert DictEnumModelFirst.model_validate_json(b'{"d": {"k": 1, "k": 2}}').d is DictEnum.FIRST
    assert DictEnumModelFirst.model_validate_bytes(b"d:\n  k: 1\n  k: 2\n", "yaml").d is DictEnum.FIRST


def test_fixed_tuple_constraints_enum_deferral_dataclass_init_false_and_plain_dup() -> None:
    # 1. Fixed-length tuple ignores min/max_length while enforcing tuple_length; variadic enforces min_length.
    class FixedTupleConstraints(Model):
        pair_min: tuple[int, int] = Field(min_length=3)
        pair_max: tuple[int, int] = Field(max_length=1)

    for res in (
        FixedTupleConstraints.model_validate({"pair_min": (1, 2), "pair_max": (3, 4)}),
        FixedTupleConstraints.model_validate_json(b'{"pair_min": [1, 2], "pair_max": [3, 4]}'),
        FixedTupleConstraints.model_validate_bytes(b"pair_min:\n  - 1\n  - 2\npair_max:\n  - 3\n  - 4\n", "yaml"),
    ):
        assert res.pair_min == (1, 2) and res.pair_max == (3, 4)

    fixed_schema = FixedTupleConstraints.model_json_schema()
    for prop_name in ("pair_min", "pair_max"):
        prop = fixed_schema["properties"][prop_name]
        assert prop["minItems"] == 2 and prop["maxItems"] == 2 and len(prop["prefixItems"]) == 2

    for fn in (
        lambda: FixedTupleConstraints.model_validate({"pair_min": (1,), "pair_max": (3, 4, 5)}),
        lambda: FixedTupleConstraints.model_validate_json(b'{"pair_min": [1], "pair_max": [3, 4, 5]}'),
        lambda: FixedTupleConstraints.model_validate_bytes(b"pair_min:\n  - 1\npair_max:\n  - 3\n  - 4\n  - 5\n", "yaml"),
    ):
        _assert_val_err(fn, [(("pair_min",), "tuple_length"), (("pair_max",), "tuple_length")])

    class VariadicTupleConstraints(Model):
        items: tuple[int, ...] = Field(min_length=3)

    assert VariadicTupleConstraints.model_json_schema()["properties"]["items"]["minItems"] == 3
    for fn in (
        lambda: VariadicTupleConstraints.model_validate({"items": (1, 2)}),
        lambda: VariadicTupleConstraints.model_validate_json(b'{"items": [1, 2]}'),
        lambda: VariadicTupleConstraints.model_validate_bytes(b"items:\n  - 1\n  - 2\n", "yaml"),
    ):
        _assert_val_err(fn, [(("items",), "too_short")])

    # 2. PlanNode::Enum hook reachability & deferral across dict[str, DictEnum], fields, AliasChoices, AliasPath.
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
        assert fn() == {"a": DictEnum.FIRST} and missing_calls == []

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
        lambda: DictEnumFieldLast.model_validate_json(b'{"d": "boom", "d": {"k": 1}, "m": {"x": "boom", "x": {"k": 2}}}'),
        lambda: DictEnumFieldLast.model_validate_bytes(b"d: boom\nd:\n  k: 1\nm:\n  x: boom\n  x:\n    k: 2\n", "yaml"),
        lambda: DictEnumFieldLast.model_validate_json(b'{"d": {"boom": 1}, "d": {"k": 1}, "m": {"x": {"boom": 1}, "x": {"k": 2}}}'),
        lambda: DictEnumFieldLast.model_validate_bytes(b"d:\n  boom: 1\nd:\n  k: 1\nm:\n  x:\n    boom: 1\n  x:\n    k: 2\n", "yaml"),
    ):
        missing_calls.clear()
        res = fn()
        assert res.d is DictEnum.FIRST and res.m == {"x": DictEnum.SECOND} and missing_calls == []

    def _alias_enum_cls(dup: Literal["last", "first", "refuse"], alias: Any, _enum: Any = DictEnum) -> type[Model]:
        DictEnum = _enum  # noqa: N806 — bind in local frame for postponed annotation lookup

        class _M(Model):
            model_config: ConfigDict = {"duplicate_keys": dup}
            d: DictEnum = Field(validation_alias=alias)  # type: ignore[valid-type]

        return _M

    ac_last, ac_first, ac_ref = (
        _alias_enum_cls(d, AliasChoices("primary", "fallback")) for d in ("last", "first", "refuse")
    )
    ap_last, ap_first, ap_ref = (
        _alias_enum_cls(d, AliasPath("meta", "d")) for d in ("last", "first", "refuse")
    )

    for cls in (ac_last, ac_first):
        for pj, py in (
            (b'{"fallback": {"boom": 1}, "primary": {"k": 1}}', b"fallback:\n  boom: 1\nprimary:\n  k: 1\n"),
            (b'{"fallback": "boom", "primary": {"k": 1}}', b"fallback: boom\nprimary:\n  k: 1\n"),
        ):
            for fn in (lambda c=cls, j=pj: c.model_validate_json(j), lambda c=cls, y=py: c.model_validate_bytes(y, "yaml")):
                missing_calls.clear()
                assert fn().d is DictEnum.FIRST and missing_calls == []

    for cls, pj, py, want in (
        (ac_last, b'{"primary": {"boom": 1}, "primary": {"k": 2}}', b"primary:\n  boom: 1\nprimary:\n  k: 2\n", DictEnum.SECOND),
        (ac_first, b'{"primary": {"k": 1}, "primary": {"boom": 1}}', b"primary:\n  k: 1\nprimary:\n  boom: 1\n", DictEnum.FIRST),
        (ap_last, b'{"meta": {"d": {"boom": 1}}, "meta": {"d": {"k": 2}}}', b"meta:\n  d:\n    boom: 1\nmeta:\n  d:\n    k: 2\n", DictEnum.SECOND),
        (ap_last, b'{"meta": {"d": {"k": 1, "k": 2}}}', b"meta:\n  d:\n    k: 1\n    k: 2\n", DictEnum.SECOND),
        (ap_first, b'{"meta": {"d": {"k": 1}}, "meta": {"d": {"boom": 1}}}', b"meta:\n  d:\n    k: 1\nmeta:\n  d:\n    boom: 1\n", DictEnum.FIRST),
        (ap_first, b'{"meta": {"d": {"k": 1, "k": 2}}}', b"meta:\n  d:\n    k: 1\n    k: 2\n", DictEnum.FIRST),
    ):
        assert cls.model_validate_json(pj).d is want and cls.model_validate_bytes(py, "yaml").d is want

    for cls, pj, py in (
        (ac_ref, b'{"primary": {"k": 1}, "primary": {"k": 2}}', b"primary:\n  k: 1\nprimary:\n  k: 2\n"),
        (ac_ref, b'{"primary": {"k": 1, "k": 2}}', b"primary:\n  k: 1\n  k: 2\n"),
        (ap_ref, b'{"meta": {"d": {"k": 1}}, "meta": {"d": {"k": 2}}}', b"meta:\n  d:\n    k: 1\nmeta:\n  d:\n    k: 2\n"),
        (ap_ref, b'{"meta": {"d": {"k": 1, "k": 2}}}', b"meta:\n  d:\n    k: 1\n    k: 2\n"),
    ):
        for fn in (lambda c=cls, j=pj: c.model_validate_json(j), lambda c=cls, y=py: c.model_validate_bytes(y, "yaml")):
            with pytest.raises(SturyValidationError) as exc_r:
                fn()
            assert any(e["type"] == "duplicate_key" for e in exc_r.value.errors())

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
        assert isinstance(res, ComputedDC) and (res.x, res.doubled, res.tag) == (7, 14, "x=7")

    class ModelWithComputedDC(Model):
        dc: ComputedDC

    for res in (
        ModelWithComputedDC.model_validate({"dc": {"x": 5}}),
        ModelWithComputedDC.model_validate_json(b'{"dc": {"x": 5}}'),
        ModelWithComputedDC.model_validate_bytes(b"dc:\n  x: 5\n", "yaml"),
    ):
        assert isinstance(res.dc, ComputedDC) and (res.dc.x, res.dc.doubled, res.dc.tag) == (5, 10, "x=5")


def test_local_hint_cache_batch_depth_and_exclude_none_enum_json() -> None:
    import pyarrow as pa

    # 1. Function-local Models under `from __future__ import annotations` cache resolved hints on
    #    the class so `TypeAdapter` and other functions' models/subclasses still resolve them.
    with _exec_temp_module(
        "_stury_test_cached_local_hints_mod",
        "from __future__ import annotations\n"
        "import dataclasses\n"
        "from datetime import date\n"
        "from typing import Annotated, Literal, TypedDict, Union\n"
        "from stury import Field, Model, TypeAdapter\n"
        "class ModChild(Model):\n    d: date\n"
        "def make_models():\n"
        "    class Inner(Model):\n        x: int\n"
        "    class Outer(Model):\n        inner: Inner\n"
        "    return Inner, Outer\n"
        "def embed_in_other_fn(Outer):\n"
        "    class Inner(Model):\n        y: str\n"
        "    class Wrapper(Model):\n        outer: Outer\n        other: Inner\n"
        "    return Wrapper, Inner\n"
        "def subclass_in_other_fn(Outer):\n"
        "    class Inner(Model):\n        y: str\n"
        "    class Sub(Outer):\n        other: Inner\n"
        "    return Sub, Inner\n"
        "def make_local_disc():\n"
        "    CatTag, DogTag = Literal['cat'], Literal['dog']\n"
        "    class Whiskers(Model):\n        count: int\n"
        "    class Cat(Model):\n        kind: CatTag\n        whiskers: Whiskers\n"
        "    class Dog(Model):\n        kind: DogTag\n        bark: bool\n"
        "    return Cat, Dog, Whiskers\n"
        "def make_rebuilt():\n"
        "    class A(Model):\n        b: B\n"
        "    class B(Model):\n        n: int\n"
        "    A.model_rebuild()\n"
        "    return A, B\n"
        "def make_local_dc_and_td_adapters():\n"
        "    @dataclasses.dataclass\n"
        "    class InnerDC:\n        x: int\n"
        "    @dataclasses.dataclass\n"
        "    class OuterDC:\n        inner: InnerDC\n"
        "    class InnerTD(TypedDict):\n        x: int\n"
        "    class OuterTD(TypedDict):\n        inner: InnerTD\n"
        "    date = 'shadowed'\n"
        "    return TypeAdapter(list[OuterDC]), InnerDC, OuterDC, TypeAdapter(list[OuterTD]), TypeAdapter(ModChild)\n",
    ) as fake_mod:
        Inner, Outer = fake_mod.make_models()
        ta_outer_list = TypeAdapter(list[Outer])
        assert ta_outer_list.validate_python([{"inner": {"x": 1}}]) == [Outer(inner=Inner(x=1))]

        Wrapper, OtherInner = fake_mod.embed_in_other_fn(Outer)
        wrapped = Wrapper.model_validate({"outer": {"inner": {"x": 7}}, "other": {"y": "ok"}})
        assert isinstance(wrapped.outer.inner, Inner) and wrapped.outer.inner.x == 7
        assert isinstance(wrapped.other, OtherInner) and wrapped.other.y == "ok"

        Sub, SubInner = fake_mod.subclass_in_other_fn(Outer)
        sub_val = Sub.model_validate({"inner": {"x": 9}, "other": {"y": "hi"}})
        assert isinstance(sub_val.inner, Inner) and sub_val.inner.x == 9
        assert isinstance(sub_val.other, SubInner) and sub_val.other.y == "hi"

        Cat, Dog, Whiskers = fake_mod.make_local_disc()
        ta_pet = TypeAdapter(Annotated[Union[Cat, Dog], Field(discriminator="kind")])
        cat = ta_pet.validate_python({"kind": "cat", "whiskers": {"count": 12}})
        assert isinstance(cat, Cat) and isinstance(cat.whiskers, Whiskers) and cat.whiskers.count == 12

        A, B = fake_mod.make_rebuilt()
        ta_a = TypeAdapter(list[A])
        assert ta_a.validate_python([{"b": {"n": 42}}]) == [A(b=B(n=42))]

        ta_dc, InnerDC, OuterDC, ta_td, ta_mod_child = fake_mod.make_local_dc_and_td_adapters()
        assert ta_dc.validate_python([{"inner": {"x": 3}}]) == [OuterDC(inner=InnerDC(x=3))]
        assert ta_td.validate_python([{"inner": {"x": 4}}]) == [{"inner": {"x": 4}}]
        assert ta_mod_child.validate_python({"d": "2026-02-01"}).d == datetime.date(2026, 2, 1)

        _assert_raises_val(
            lambda: ta_outer_list.validate_python([{"inner": {"x": "bad"}}]),
            lambda: ta_outer_list.validate_json(b'[{"inner": {"x": "bad"}}]'),
            lambda: Wrapper.model_validate({"outer": {"inner": {"x": "bad"}}, "other": {"y": "ok"}}),
            lambda: Wrapper.model_validate({"outer": {"inner": {"x": 7}}, "other": {"y": 123}}),
            lambda: Sub.model_validate({"inner": {"x": "bad"}, "other": {"y": "hi"}}),
            lambda: ta_pet.validate_python({"kind": "cat", "whiskers": {"count": "bad"}}),
            lambda: ta_a.validate_python([{"b": {"n": "nope"}}]),
            lambda: ta_dc.validate_python([{"inner": {"x": "bad"}}]),
            lambda: ta_td.validate_python([{"inner": {"x": "bad"}}]),
        )

    # 2. VectorBatch/Arrow path (`batch.rs::scalar_to_captured`) propagates nesting depth across nested
    #    List/Struct columns and into Variant values, enforcing MAX_MODEL_DEPTH = 512.
    def _encode_nested_variant_arrays(levels: int) -> bytes:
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
        var_fields = [pa.field("metadata", pa.binary(), nullable=False), pa.field("value", pa.binary(), nullable=False)]
        arr: pa.Array = pa.StructArray.from_arrays(
            [pa.array([b"\x01\x00\x00"], type=pa.binary()), pa.array([_encode_nested_variant_arrays(variant_arrays)], type=pa.binary())],
            fields=var_fields,
        )
        field = pa.field("inner", arr.type, metadata={b"ARROW:extension:name": b"arrow.parquet.variant"})
        for i in range(wrapper_levels):
            arr = (
                pa.StructArray.from_arrays([arr], fields=[field])
                if i % 2 == 0
                else pa.ListArray.from_arrays(pa.array([0, 1], type=pa.int32()), arr, type=pa.list_(field))
            )
            field = pa.field("inner", arr.type)
        return pa.RecordBatch.from_arrays([arr], names=["payload"])

    class DeepRow(Model):
        payload: Any

    class EmptyRow(Model):
        pass

    rb_ok = _build_nested_variant_batch(10, 502)
    ok_rows = DeepRow.model_validate_many(rb_ok)
    assert len(ok_rows) == 1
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
    assert depth_walked == 512 and len(EmptyRow.model_validate_many(rb_ok)) == 1

    rb_over = _build_nested_variant_batch(10, 503)
    for cls in (DeepRow, EmptyRow):
        with pytest.raises(stury.SturyLimitError):
            cls.model_validate_many(rb_over)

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
    for dump_fn in (
        lambda: host.model_dump(mode="json", exclude_none=True),
        lambda: json.loads(host.model_dump_json(exclude_none=True)),
    ):
        child_val_calls.clear()
        assert dump_fn() == expected_excl and child_val_calls == [1]

    assert json.loads(host.model_dump_json(exclude_none=False)) == {
        "e_empty": None, "e_nested": None, "e_kept": "ok", "child_none": None, "child_val": {"k": 1},
        "comp_enum": None, "comp_child_none": None, "extra_enum": None, "extra_child": None, "extra_kept": "ok",
    }


def test_shadowed_local_models_cross_module_bases_and_rebuilt_grandchild() -> None:
    mod_a_name = "_stury_shadow_local_mod_a"
    code_a = (
        "from __future__ import annotations\n"
        "from typing import Generic, TypeVar\n"
        "from stury import Model, TypeAdapter\n"
        "T = TypeVar('T')\n"
        "class Payload(Model):\n    v: str\n"
        "class Target(Model):\n    kind: str\n"
        "class Tag(Model):\n    code: int\n"
        "class CrossBase(Model):\n    tag: Tag\n"
        "def make_shadowed_local():\n"
        "    class Payload(Model):\n        v: int\n"
        "    class LocalInner(Model):\n        payload: Payload\n"
        "    class Box(Model, Generic[T]):\n        item: T\n        payload: Payload\n"
        "    return LocalInner, Payload, Box\n"
        "def use_in_other_fn(LocalInner, Box):\n"
        "    class Payload(Model):\n        v: float\n"
        "    class OtherOuter(Model):\n        inner: LocalInner\n        own: Payload\n"
        "    class OtherSub(LocalInner):\n        own: Payload\n"
        "    class OtherArg(Model):\n        p: Payload\n"
        "    return OtherOuter, OtherSub, Payload, OtherArg, Box[OtherArg], TypeAdapter(LocalInner), TypeAdapter(list[LocalInner]), TypeAdapter(Box[int])\n"
        "def make_rebuilt_chain():\n"
        "    class Base(Model):\n        t: Target\n"
        "    class Child(Base):\n        pass\n"
        "    class ChildWithField(Base):\n        extra: int\n"
        "    class Target(Model):\n        kind: int\n"
        "    Child.model_rebuild(); ChildWithField.model_rebuild()\n"
        "    return Base, Child, ChildWithField, Target\n"
        "def make_rebuilt_chain_unshadowed():\n"
        "    class Base(Model):\n        t: OnlyLocalTarget\n"
        "    class Child(Base):\n        pass\n"
        "    class OnlyLocalTarget(Model):\n        n: int\n"
        "    Child.model_rebuild()\n"
        "    return Child, OnlyLocalTarget\n"
        "LocalInner, LocalPayload, LocalBox = make_shadowed_local()\n"
        "class ModOuter(Model):\n    inner: LocalInner\n    own: Payload\n"
        "class ModSub(LocalInner):\n    own: Payload\n"
        "IntBox = LocalBox[int]\n"
        "class SubIntBox(IntBox):\n    own: Payload\n"
        "RebuiltBase, RebuiltChild, RebuiltChildWithField, LocalTarget = make_rebuilt_chain()\n"
        "class GrandChild(RebuiltChild):\n    pass\n"
        "class GrandChildWithField(RebuiltChildWithField):\n    pass\n"
        "UnshadowedChild, OnlyLocalTarget = make_rebuilt_chain_unshadowed()\n"
        "class UnshadowedGrandChild(UnshadowedChild):\n    pass\n"
    )
    code_b = (
        f"from __future__ import annotations\nfrom stury import Model\nfrom {mod_a_name} import CrossBase\n"
        "class Tag(Model):\n    code: str\n"
        "class CrossChild(CrossBase):\n    own_tag: Tag\n"
    )
    with _exec_temp_module(mod_a_name, code_a) as mod_a, _exec_temp_module("_stury_shadow_local_mod_b", code_b) as mod_b:
        # 1-3. Module-scope embedding, subclassing, TypeAdapter, and Generic specialization.
        mo = mod_a.ModOuter.model_validate({"inner": {"payload": {"v": 7}}, "own": {"v": "hi"}})
        assert isinstance(mo.inner.payload, mod_a.LocalPayload) and mo.inner.payload.v == 7
        assert isinstance(mo.own, mod_a.Payload) and mo.own.v == "hi"
        ms = mod_a.ModSub.model_validate({"payload": {"v": 9}, "own": {"v": "ok"}})
        assert isinstance(ms.payload, mod_a.LocalPayload) and ms.payload.v == 9 and isinstance(ms.own, mod_a.Payload)

        ta_single, ta_list, ta_box_list = TypeAdapter(mod_a.LocalInner), TypeAdapter(list[mod_a.LocalInner]), TypeAdapter(list[mod_a.IntBox])
        assert isinstance(ta_single.validate_python({"payload": {"v": 11}}).payload, mod_a.LocalPayload)
        assert isinstance(ta_list.validate_python([{"payload": {"v": 12}}])[0].payload, mod_a.LocalPayload)
        ib = mod_a.IntBox.model_validate({"item": 5, "payload": {"v": 13}})
        assert ib.item == 5 and isinstance(ib.payload, mod_a.LocalPayload) and ib.payload.v == 13
        sib = mod_a.SubIntBox.model_validate({"item": 6, "payload": {"v": 14}, "own": {"v": "s"}})
        assert isinstance(sib.payload, mod_a.LocalPayload) and isinstance(sib.own, mod_a.Payload)
        assert isinstance(ta_box_list.validate_python([{"item": 1, "payload": {"v": 2}}])[0].payload, mod_a.LocalPayload)

        # 4. Inside another function with its own distinct shadowed `Payload(v: float)`.
        OtherOuter, OtherSub, OtherPayload, OtherArg, ArgBox, ta_o1, ta_ol, ta_ob = mod_a.use_in_other_fn(mod_a.LocalInner, mod_a.LocalBox)
        oo = OtherOuter.model_validate({"inner": {"payload": {"v": 3}}, "own": {"v": 1.5}})
        assert isinstance(oo.inner.payload, mod_a.LocalPayload) and isinstance(oo.own, OtherPayload)
        osub = OtherSub.model_validate({"payload": {"v": 4}, "own": {"v": 2.5}})
        assert isinstance(osub.payload, mod_a.LocalPayload) and isinstance(osub.own, OtherPayload)
        ab = ArgBox.model_validate({"item": {"p": {"v": 3.5}}, "payload": {"v": 8}})
        assert isinstance(ab.item, OtherArg) and isinstance(ab.item.p, OtherPayload) and isinstance(ab.payload, mod_a.LocalPayload)
        assert isinstance(ta_o1.validate_python({"payload": {"v": 1}}).payload, mod_a.LocalPayload)
        assert isinstance(ta_ol.validate_python([{"payload": {"v": 2}}])[0].payload, mod_a.LocalPayload)
        assert isinstance(ta_ob.validate_python({"item": 9, "payload": {"v": 10}}).payload, mod_a.LocalPayload)

        # 5-6. Rebuilt grandchildren & cross-module base.
        gc_val = mod_a.GrandChild.model_validate({"t": {"kind": 42}})
        gc_wf = mod_a.GrandChildWithField.model_validate({"t": {"kind": 43}, "extra": 7})
        ugc = mod_a.UnshadowedGrandChild.model_validate({"t": {"n": 99}})
        cc = mod_b.CrossChild.model_validate({"tag": {"code": 101}, "own_tag": {"code": "abc"}})
        assert isinstance(gc_val.t, mod_a.LocalTarget) and gc_val.t.kind == 42
        assert isinstance(gc_wf.t, mod_a.LocalTarget) and (gc_wf.t.kind, gc_wf.extra) == (43, 7)
        assert isinstance(ugc.t, mod_a.OnlyLocalTarget) and ugc.t.n == 99
        assert isinstance(cc.tag, mod_a.Tag) and cc.tag.code == 101 and isinstance(cc.own_tag, mod_b.Tag) and cc.own_tag.code == "abc"

        _assert_raises_val(
            lambda: mod_a.ModOuter.model_validate({"inner": {"payload": {"v": "bad"}}, "own": {"v": "hi"}}),
            lambda: mod_a.ModSub.model_validate({"payload": {"v": "bad"}, "own": {"v": "ok"}}),
            lambda: ta_single.validate_python({"payload": {"v": "not-int"}}),
            lambda: ta_list.validate_python([{"payload": {"v": "not-int"}}]),
            lambda: mod_a.IntBox.model_validate({"item": 5, "payload": {"v": "bad"}}),
            lambda: mod_a.IntBox.model_validate({"item": "bad", "payload": {"v": 13}}),
            lambda: ta_box_list.validate_python([{"item": 1, "payload": {"v": "bad"}}]),
            lambda: OtherOuter.model_validate({"inner": {"payload": {"v": "bad"}}, "own": {"v": 1.5}}),
            lambda: ArgBox.model_validate({"item": {"p": {"v": 3.5}}, "payload": {"v": "bad"}}),
            lambda: ta_o1.validate_python({"payload": {"v": "bad"}}),
            lambda: ta_ol.validate_python([{"payload": {"v": "bad"}}]),
            lambda: ta_ob.validate_python({"item": 9, "payload": {"v": "bad"}}),
            lambda: mod_a.GrandChild.model_validate({"t": {"kind": "wrong-mod-target"}}),
            lambda: mod_a.GrandChildWithField.model_validate({"t": {"kind": "wrong"}, "extra": 7}),
            lambda: mod_a.UnshadowedGrandChild.model_validate({"t": {"n": "bad"}}),
            lambda: mod_b.CrossChild.model_validate({"tag": {"code": "not-int"}, "own_tag": {"code": "abc"}}),
        )

        # 7. Explicit `_types_namespace` overrides cached out-of-scope local hints cleanly.
        class OverridePayload(Model):
            v: bool

        mod_a.LocalInner.model_rebuild(_types_namespace={"Payload": OverridePayload})
        overridden = mod_a.LocalInner.model_validate({"payload": {"v": True}})
        assert isinstance(overridden.payload, OverridePayload) and overridden.payload.v is True


def test_empty_tuple_validation_and_json_schema() -> None:
    import pyarrow as pa
    from typing import Tuple

    class EmptyTupleModel(Model):
        t_builtin: tuple[()]
        t_typing: Tuple[()]
        t_bare_builtin: tuple
        t_bare_typing: Tuple

    schema = EmptyTupleModel.model_json_schema()
    for prop_name in ("t_builtin", "t_typing"):
        prop = schema["properties"][prop_name]
        assert prop["type"] == "array" and prop["minItems"] == 0 and prop["maxItems"] == 0 and "prefixItems" not in prop
    for prop_name in ("t_bare_builtin", "t_bare_typing"):
        prop = schema["properties"][prop_name]
        assert prop["type"] == "array" and not ({"prefixItems", "minItems", "maxItems"} & set(prop))

    for res in (
        EmptyTupleModel.model_validate({"t_builtin": (), "t_typing": [], "t_bare_builtin": (1, "a"), "t_bare_typing": [2, "b"]}),
        EmptyTupleModel.model_validate_json(b'{"t_builtin": [], "t_typing": [], "t_bare_builtin": [1, "a"], "t_bare_typing": [2, "b"]}'),
        EmptyTupleModel.model_validate_bytes(b"t_builtin: []\nt_typing: []\nt_bare_builtin: [1, a]\nt_bare_typing: [2, b]\n", "yaml"),
    ):
        assert (res.t_builtin, res.t_typing, res.t_bare_builtin, res.t_bare_typing) == ((), (), (1, "a"), (2, "b"))

    want_len_errs = [(("t_builtin",), "tuple_length"), (("t_typing",), "tuple_length")]
    for fn in (
        lambda: EmptyTupleModel.model_validate({"t_builtin": (1,), "t_typing": [{}], "t_bare_builtin": (), "t_bare_typing": ()}),
        lambda: EmptyTupleModel.model_validate_json(b'{"t_builtin": [1], "t_typing": [{}], "t_bare_builtin": [], "t_bare_typing": []}'),
        lambda: EmptyTupleModel.model_validate_bytes(b"t_builtin: [1]\nt_typing: [{}]\nt_bare_builtin: []\nt_bare_typing: []\n", "yaml"),
    ):
        _assert_val_err(fn, want_len_errs)

    for tp in (tuple[()], Tuple[()]):
        ta = TypeAdapter(tp)
        ta_schema = ta.json_schema()
        assert ta_schema["type"] == "array" and ta_schema["minItems"] == 0 and ta_schema["maxItems"] == 0 and "prefixItems" not in ta_schema
        assert ta.validate_python(()) == () and ta.validate_python([]) == () and ta.validate_json(b"[]") == ()
        for bad_fn in (lambda t=ta: t.validate_python([1]), lambda t=ta: t.validate_json(b"[1]")):
            _assert_val_err(bad_fn, [((), "tuple_length")])

    class ArrowEmptyTupleRow(Model):
        t_builtin: tuple[()]
        t_typing: Tuple[()]

    rb_ok = pa.RecordBatch.from_arrays(
        [pa.array([[]], type=pa.list_(pa.int64())), pa.array([[]], type=pa.list_(pa.int64()))],
        names=["t_builtin", "t_typing"],
    )
    rows_ok = ArrowEmptyTupleRow.model_validate_many(rb_ok)
    assert len(rows_ok) == 1 and (rows_ok[0].t_builtin, rows_ok[0].t_typing) == ((), ())

    rb_bad = pa.RecordBatch.from_arrays(
        [pa.array([[1]], type=pa.list_(pa.int64())), pa.array([[2]], type=pa.list_(pa.int64()))],
        names=["t_builtin", "t_typing"],
    )
    _assert_val_err(lambda: ArrowEmptyTupleRow.model_validate_many(rb_bad), want_len_errs)


def test_cyclic_model_serializer_and_wrap_dump_depth_and_cycles() -> None:
    # 1. Cyclic `@model_serializer` (`return self` and `return {"self": self}`) detects cycle on 1st call.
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
        for host_obj, log in (
            (HostDirect(), self_calls),
            (HostDict(), dict_calls),
            (HostComputed(), dict_calls),
            (HostExtra(ext=ReturnDictSelfSer()), dict_calls),
        ):
            log.clear()
            with pytest.raises(stury.SturyError, match="circular reference"):
                host_obj.model_dump_json(exclude_none=exclude_none)
            assert len(log) == 1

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
    assert json.loads(DagHost(a=leaf, b=leaf).model_dump_json(exclude_none=True)) == {"a": {"v": 5}, "b": {"v": 5}}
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

    # 3. `A -> B(wrap) -> A` and self-cycle detection with single traversal (`calls == 1`).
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
    a.b = WrapB(a=a)
    self_wrap = WrapB()
    self_wrap.a = self_wrap
    for fn in (
        lambda: a.model_dump(),
        lambda: a.model_dump(mode="json"),
        lambda: a.model_dump_json(exclude_none=False),
        lambda: a.model_dump_json(exclude_none=True),
        lambda: self_wrap.model_dump(),
    ):
        wrap_calls.clear()
        with pytest.raises(stury.SturyError, match="circular reference"):
            fn()
        assert len(wrap_calls) == 1

    # 4. Deep non-cyclic recursive `@model_serializer(mode="wrap")` chain hits `MAX_MODEL_DEPTH`.
    class DeepWrapNode(Model):
        child: Any = None

        @model_serializer(mode="wrap")
        def _wrap(self, handler: Any) -> Any:
            return handler()

    root = cur = DeepWrapNode()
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
    mod_a_name = "_stury_shadow_name_mod_a"
    code_a = (
        "from __future__ import annotations\nfrom stury import Model\n"
        "class Tag(Model):\n    code: int\n"
        "class CrossBase(Model):\n    tag: Tag\n"
        "class Node(Model):\n    val: int\n    nxt: Node | None = None\n"
        "class Namespace:\n"
        "    class Tag(CrossBase):\n        label: str\n        own: Tag | None = None\n"
        "    class Node(Node):\n        label: str\n        sub_nxt: Node | None = None\n"
        "def make_local_shadowed():\n"
        "    class Tag(Model):\n        code: int\n"
        "    class LocalBase(Model):\n        tag: Tag\n"
        "    class Tag(LocalBase):\n        label: str\n"
        "    return Tag, LocalBase, LocalBase.__stury_resolved_hints__['tag']\n"
    )
    code_b = (
        f"from __future__ import annotations\nfrom stury import Model\nfrom {mod_a_name} import CrossBase, Node as BaseNode\n"
        "class Tag(CrossBase):\n    label: str\n    own_tag: Tag | None = None\n"
        "class Node(BaseNode):\n    label: str\n    sub_nxt: Node | None = None\n"
    )
    with _exec_temp_module(mod_a_name, code_a) as mod_a, _exec_temp_module("_stury_shadow_name_mod_b", code_b) as mod_b:
        bt = mod_b.Tag.model_validate({"tag": {"code": 7}, "label": "outer", "own_tag": {"tag": {"code": 8}, "label": "inner"}})
        assert type(bt.tag) is mod_a.Tag and bt.tag.code == 7
        assert type(bt.own_tag) is mod_b.Tag and bt.own_tag.label == "inner" and type(bt.own_tag.tag) is mod_a.Tag

        bn = mod_b.Node.model_validate({"val": 1, "label": "root", "nxt": {"val": 2, "nxt": {"val": 3}}, "sub_nxt": {"val": 4, "label": "child"}})
        assert type(bn.nxt) is mod_a.Node and bn.nxt.val == 2 and type(bn.nxt.nxt) is mod_a.Node and bn.nxt.nxt.val == 3
        assert type(bn.sub_nxt) is mod_b.Node and bn.sub_nxt.label == "child"

        nt = mod_a.Namespace.Tag.model_validate({"tag": {"code": 10}, "label": "ns-outer", "own": {"tag": {"code": 11}, "label": "ns-inner"}})
        assert type(nt.tag) is mod_a.Tag and type(nt.own) is mod_a.Namespace.Tag and type(nt.own.tag) is mod_a.Tag

        nn = mod_a.Namespace.Node.model_validate({"val": 1, "label": "ns-root", "nxt": {"val": 2}, "sub_nxt": {"val": 3, "label": "ns-child"}})
        assert type(nn.nxt) is mod_a.Node and type(nn.sub_nxt) is mod_a.Namespace.Node

        LocalSubTag, _, orig_local_tag = mod_a.make_local_shadowed()
        lt = LocalSubTag.model_validate({"tag": {"code": 55}, "label": "loc"})
        assert type(lt.tag) is orig_local_tag and lt.tag.code == 55

        _assert_raises_val(
            lambda: mod_b.Tag.model_validate({"tag": {"code": "bad"}, "label": "outer"}),
            lambda: mod_b.Tag.model_validate({"tag": {"code": 7}, "label": "outer", "own_tag": {"tag": {"code": 8}}}),
            lambda: mod_b.Node.model_validate({"val": 1, "label": "root", "sub_nxt": {"val": 4}}),
            lambda: mod_a.Namespace.Tag.model_validate({"tag": {"code": "bad"}, "label": "ns"}),
            lambda: mod_a.Namespace.Node.model_validate({"val": 1, "label": "ns-root", "sub_nxt": {"val": 3}}),
            lambda: LocalSubTag.model_validate({"tag": {"code": "bad"}, "label": "loc"}),
        )


def test_pretty_json_exclude_none_model_serializer_and_enum_cyclic_ser() -> None:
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
    expected = '{\n  "kept": {\n    "a": 1,\n    "nested": [\n      2,\n      3\n    ]\n  },\n  "kept_enum": {\n    "a": 9,\n    "nested": [\n      2,\n      3\n    ]\n  }\n}'
    assert PrettyHost().model_dump_bytes("json", exclude_none=True, compact=False).decode("utf-8") == expected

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
        for member, log in ((CyclicModelEnum.DICT_LOOP, enum_dict_calls), (CyclicModelEnum.SELF_LOOP, enum_self_calls)):
            log.clear()
            with pytest.raises(stury.SturyError, match="circular reference"):
                EnumCycleHost(item=member).model_dump_json(exclude_none=exclude_none)
            assert len(log) == 1


def test_py39_py310_co_qualname_absent_local_scope_suffix_matching() -> None:
    from stury.models import _caller_localns, _caller_scope_prefix, _same_local_scope

    def _fake_cls(module: str, qualname: str) -> type:
        cls = type(qualname.rsplit(".", 1)[-1], (), {})
        cls.__module__ = module
        cls.__qualname__ = qualname
        return cls

    mod = "_stury_fake_py39_mod"
    py39_code = types.SimpleNamespace(co_name="inner")
    py39_frame = types.SimpleNamespace(f_code=py39_code, f_globals={"__name__": mod}, f_locals={"Payload": int})
    suffix_prefix = _caller_scope_prefix(py39_code)
    assert suffix_prefix == ".inner.<locals>."

    cases = [
        (_fake_cls(mod, "inner.<locals>.Local"), "inner.<locals>.", True, True),
        (_fake_cls(mod, "Holder.inner.<locals>.Local"), "Holder.inner.<locals>.", True, False),
        (_fake_cls(mod, "outer.<locals>.inner.<locals>.Local"), "outer.<locals>.inner.<locals>.", True, False),
        (_fake_cls(mod, "my_inner.<locals>.Local"), "my_inner.<locals>.", False, False),
        (_fake_cls(mod, "Holder.my_inner.<locals>.Local"), "Holder.my_inner.<locals>.", False, False),
        (_fake_cls(mod, "outer.<locals>.inner.<locals>.deeper.<locals>.Local"), "outer.<locals>.inner.<locals>.deeper.<locals>.", False, False),
        (_fake_cls(mod, "Local"), None, False, False),
        (_fake_cls("_stury_other_mod", "Holder.inner.<locals>.Local"), "Holder.inner.<locals>.", False, False),
    ]
    py311_code = types.SimpleNamespace(co_name="inner", co_qualname="inner")
    py311_frame = types.SimpleNamespace(f_code=py311_code, f_globals={"__name__": mod}, f_locals={"Payload": int})
    exact_prefix = _caller_scope_prefix(py311_code)
    assert exact_prefix == "inner.<locals>."

    for cls, origin, match_39, match_311 in cases:
        assert _same_local_scope(cls, mod, suffix_prefix) is match_39
        assert _same_local_scope(cls, mod, exact_prefix) is match_311
        if origin is not None:
            want_39 = ({"Payload": int}, (mod, origin)) if match_39 else (None, None)
            want_311 = ({"Payload": int}, (mod, origin)) if match_311 else (None, None)
            assert _caller_localns(cls, py39_frame, origin) == want_39
            assert _caller_localns(cls, py311_frame, origin) == want_311


def test_hint_resolution_empty_locals_builtin_shadow_and_explicit_rebuild() -> None:
    import builtins

    with _exec_temp_module(
        "_stury_hint_edge_cases_mod",
        "from __future__ import annotations\nfrom stury import Model\n"
        "class ForwardBase(Model):\n    target: LaterTarget | None = None\n"
        "def make_empty_local_subclass():\n"
        "    class LaterTarget(ForwardBase):\n        label: str\n        own: LaterTarget | None = None\n"
        "    return LaterTarget\n"
        "EmptyLocalSub = make_empty_local_subclass()\n"
        "class LaterTarget(Model):\n    code: int\n"
        "class BytesBase(Model):\n    payload: bytes\n"
        "class bytes(BytesBase):\n    extra: int = 1\n    own: bytes | None = None\n"
        "class Payload(Model):\n    module_tag: str\n"
        "class Other(Model):\n    module_other: str\n"
        "class OverridePayload(Model):\n    override_flag: bool\n"
        "def make_local_bases():\n"
        "    class Payload(Model):\n        local_id: int\n"
        "    class Other(Model):\n        local_other: int\n"
        "    class PlainMixin:\n        mixin_payload: Payload\n"
        "    class LocalBase(PlainMixin, Model):\n        payload: Payload\n        items: list[Payload]\n"
        "    class LocalInner(Model):\n        payload: Payload\n        other: Other\n"
        "    return LocalBase, LocalInner, Payload, Other\n"
        "LocalBase, LocalInner, LocalPayload, LocalOther = make_local_bases()\n"
        "class Child(LocalBase):\n    extra: Extra\n"
        "class Extra(Model):\n    note: str\n",
    ) as mod:
        # (a) Empty-locals function subclassing a module-level base with a forward ref.
        assert mod.EmptyLocalSub.__stury_resolved_hints__["target"] == "LaterTarget | None"
        pre = mod.EmptyLocalSub.model_validate({"label": "pre", "target": {"code": 1}})
        assert pre.label == "pre" and pre.target == {"code": 1}

        mod.EmptyLocalSub.model_rebuild()
        rebuilt = mod.EmptyLocalSub.model_validate({"label": "root", "target": {"code": 42}, "own": {"label": "child", "target": {"code": 43}}})
        assert type(rebuilt.target) is mod.LaterTarget and rebuilt.target.code == 42
        assert type(rebuilt.own) is mod.EmptyLocalSub and type(rebuilt.own.target) is mod.LaterTarget and rebuilt.own.target.code == 43

        # (b) Subclass named after builtin `bytes` preserves `BytesBase.payload: builtins.bytes`.
        assert mod.bytes.__stury_resolved_hints__["payload"] is builtins.bytes
        b = mod.bytes.model_validate({"payload": b"abc", "extra": 2, "own": {"payload": b"def"}})
        assert (b.payload, b.extra) == (b"abc", 2) and type(b.own) is mod.bytes and b.own.payload == b"def"

        # (c) `Child.model_rebuild(_types_namespace={"Extra": Extra})` preserves out-of-scope local hints.
        mod.Child.model_rebuild(_types_namespace={"Extra": mod.Extra})
        assert mod.Child.__stury_resolved_hints__["payload"] is mod.LocalPayload
        assert mod.Child.__stury_resolved_hints__["mixin_payload"] is mod.LocalPayload
        assert mod.Child.__stury_resolved_hints__["items"] == list[mod.LocalPayload]
        assert mod.Child.__stury_resolved_hints__["extra"] is mod.Extra
        c = mod.Child.model_validate({"payload": {"local_id": 1}, "mixin_payload": {"local_id": 2}, "items": [{"local_id": 3}], "extra": {"note": "ok"}})
        assert type(c.payload) is mod.LocalPayload and type(c.mixin_payload) is mod.LocalPayload
        assert len(c.items) == 1 and type(c.items[0]) is mod.LocalPayload and type(c.extra) is mod.Extra

        mod.LocalInner.model_rebuild(_types_namespace={"Payload": mod.OverridePayload})
        assert mod.LocalInner.__stury_resolved_hints__["payload"] is mod.OverridePayload
        assert mod.LocalInner.__stury_resolved_hints__["other"] is mod.LocalOther
        li = mod.LocalInner.model_validate({"payload": {"override_flag": True}, "other": {"local_other": 9}})
        assert type(li.payload) is mod.OverridePayload and li.payload.override_flag is True
        assert type(li.other) is mod.LocalOther and li.other.local_other == 9

        _assert_raises_val(
            lambda: mod.EmptyLocalSub.model_validate({"label": "root", "target": {"label": "wrong"}}),
            lambda: mod.bytes.model_validate({"payload": {"payload": b"nested"}}),
            lambda: mod.Child.model_validate({"payload": {"module_tag": "hijacked"}, "mixin_payload": {"local_id": 2}, "items": [{"local_id": 3}], "extra": {"note": "ok"}}),
            lambda: mod.LocalInner.model_validate({"payload": {"local_id": 1}, "other": {"local_other": 9}}),
            lambda: mod.LocalInner.model_validate({"payload": {"override_flag": True}, "other": {"module_other": "hijacked"}}),
        )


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

    base = b"base: &base\n  a: 1\n  b: 2\n"
    ok_item = RefuseWrapper.model_validate_bytes(base + b"item:\n  <<: *base\n  a: 10\n", format="yaml")
    assert (ok_item.item.a, ok_item.item.b) == (10, 2)

    for cls, body in (
        (RefuseWrapper, base + b"item:\n  <<: *base\n  a: 10\n  a: 20\n"),
        (OuterLast, base + b"ignored:\n  x: 1\n  x: 2\ninner:\n  <<: *base\n  a: 10\n  a: 20\n"),
    ):
        with pytest.raises(SturyValidationError) as exc:
            cls.model_validate_bytes(body, format="yaml")
        assert any(e["type"] == "duplicate_key" for e in exc.value.errors())

    parsed = OuterLast.model_validate_bytes(
        base + b"ignored:\n  x: 1\n  x: 2\ninner:\n  a: 0\n  b: 0\ninner:\n  <<: *base\n",
        format="yaml",
    )
    assert (parsed.inner.a, parsed.inner.b) == (1, 2)



