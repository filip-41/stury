"""Compiled `stury.Model` and `stury.TypeAdapter` API backed by Rust `stury._stury`."""

from __future__ import annotations

import ast
import builtins
import collections.abc
import dataclasses
import datetime
import decimal
import enum
import inspect
import pathlib
import sys
import threading
import types
import typing
import uuid
import weakref
from typing import Any, Callable, ClassVar, Generic, Iterator, Literal, TypeVar

from stury._stury import (
    RecordBatchStream,
    _check_read_options,
    _compile_model,
    _CompiledModel,
    _dump_model_bytes,
    _dump_model_py,
    _ModelBase,
    _validate_bytes,
    _validate_json,
    _validate_many,
    _validate_python,
)

__all__ = [
    "AliasChoices",
    "AliasPath",
    "ConfigDict",
    "Field",
    "FieldInfo",
    "Model",
    "TypeAdapter",
    "computed_field",
    "field_serializer",
    "field_validator",
    "model_serializer",
    "model_validator",
]

_MISSING: Any = object()
T = TypeVar("T")
M = TypeVar("M", bound="Model")


class AliasPath:
    """Validation alias path navigating nested keys and sequence indices (e.g. `AliasPath('user', 'name')`)."""

    __slots__ = ("path",)

    def __init__(self, first: str | int, *rest: str | int) -> None:
        self.path: tuple[str | int, ...] = (first, *rest)

    def __repr__(self) -> str:
        args = ", ".join(repr(p) for p in self.path)
        return f"AliasPath({args})"

    def __eq__(self, other: object) -> bool:
        return isinstance(other, AliasPath) and self.path == other.path

    def __hash__(self) -> int:
        return hash(self.path)


class AliasChoices:
    """Priority-ordered validation alias alternatives (first matching higher priority wins over wire order)."""

    __slots__ = ("choices",)

    def __init__(self, first: str | AliasPath, *rest: str | AliasPath) -> None:
        self.choices: tuple[str | AliasPath, ...] = (first, *rest)

    def __repr__(self) -> str:
        args = ", ".join(repr(c) for c in self.choices)
        return f"AliasChoices({args})"

    def __eq__(self, other: object) -> bool:
        return isinstance(other, AliasChoices) and self.choices == other.choices

    def __hash__(self) -> int:
        return hash(self.choices)


class ConfigDict(typing.TypedDict, total=False):
    """Typed configuration dictionary for `Model.model_config`."""

    frozen: bool
    extra: Literal["ignore", "forbid", "allow"]
    strict: bool
    populate_by_name: bool
    str_strip_whitespace: bool
    coerce_numbers_to_str: bool
    duplicate_keys: Literal["last", "first", "refuse"]
    allow_inf_nan: bool
    title: str
    description: str


class FieldInfo:
    """Metadata attached to a model field via `Field(...)`."""

    def __init__(
        self,
        default: Any = _MISSING,
        *,
        default_factory: Callable[[], Any] | None = None,
        alias: str | None = None,
        validation_alias: str | AliasPath | AliasChoices | None = None,
        serialization_alias: str | None = None,
        title: str | None = None,
        description: str | None = None,
        exclude: Any = _MISSING,
        frozen: bool | None = None,
        repr: Any = _MISSING,
        strict: bool | None = None,
        gt: float | None = None,
        ge: float | None = None,
        lt: float | None = None,
        le: float | None = None,
        multiple_of: float | None = None,
        min_length: int | None = None,
        max_length: int | None = None,
        pattern: str | None = None,
        format: str | None = None,
        strip_whitespace: bool | None = None,
        max_digits: int | None = None,
        decimal_places: int | None = None,
        allow_inf_nan: bool | None = None,
        discriminator: str | None = None,
    ) -> None:
        if default is not _MISSING and default_factory is not None:
            raise ValueError("cannot specify both default and default_factory")
        self.default = default
        self.default_factory = default_factory
        self.alias = alias
        self.validation_alias = validation_alias
        self.serialization_alias = serialization_alias
        self.title = title
        self.description = description
        self.exclude: bool = False if exclude is _MISSING else bool(exclude)
        self._exclude_set: bool = exclude is not _MISSING
        self.frozen = frozen
        self.repr: bool = True if repr is _MISSING else bool(repr)
        self._repr_set: bool = repr is not _MISSING
        self.strict = strict
        self.gt = gt
        self.ge = ge
        self.lt = lt
        self.le = le
        self.multiple_of = multiple_of
        self.min_length = min_length
        self.max_length = max_length
        self.pattern = pattern
        self.format = format
        self.strip_whitespace = strip_whitespace
        self.max_digits = max_digits
        self.decimal_places = decimal_places
        self.allow_inf_nan = allow_inf_nan
        self.discriminator = discriminator

    def is_required(self) -> bool:
        return self.default is _MISSING and self.default_factory is None

    def _alias_paths(self) -> list[list[str | int]]:
        src = self.validation_alias if self.validation_alias is not None else self.alias
        if src is None:
            return []
        if isinstance(src, str):
            return [[src]]
        if isinstance(src, AliasPath):
            return [list(src.path)]
        if isinstance(src, AliasChoices):
            out: list[list[str | int]] = []
            for c in src.choices:
                if isinstance(c, str):
                    out.append([c])
                else:
                    out.append(list(c.path))
            return out
        raise TypeError(f"unsupported validation_alias type: {type(src).__name__}")

    def __repr__(self) -> str:
        parts: list[str] = []
        if self.default is not _MISSING:
            parts.append(f"default={self.default!r}")
        if self.default_factory is not None:
            parts.append(f"default_factory={self.default_factory!r}")
        if self.alias is not None:
            parts.append(f"alias={self.alias!r}")
        return f"FieldInfo({', '.join(parts)})"


def Field(
    default: Any = _MISSING,
    *,
    default_factory: Callable[[], Any] | None = None,
    alias: str | None = None,
    validation_alias: str | AliasPath | AliasChoices | None = None,
    serialization_alias: str | None = None,
    title: str | None = None,
    description: str | None = None,
    exclude: Any = _MISSING,
    frozen: bool | None = None,
    repr: Any = _MISSING,
    strict: bool | None = None,
    gt: float | None = None,
    ge: float | None = None,
    lt: float | None = None,
    le: float | None = None,
    multiple_of: float | None = None,
    min_length: int | None = None,
    max_length: int | None = None,
    pattern: str | None = None,
    format: str | None = None,
    strip_whitespace: bool | None = None,
    max_digits: int | None = None,
    decimal_places: int | None = None,
    allow_inf_nan: bool | None = None,
    discriminator: str | None = None,
) -> Any:
    """Declare field defaults, aliases, constraints, and schema metadata on a `stury.Model`."""
    return FieldInfo(
        default,
        default_factory=default_factory,
        alias=alias,
        validation_alias=validation_alias,
        serialization_alias=serialization_alias,
        title=title,
        description=description,
        exclude=exclude,
        frozen=frozen,
        repr=repr,
        strict=strict,
        gt=gt,
        ge=ge,
        lt=lt,
        le=le,
        multiple_of=multiple_of,
        min_length=min_length,
        max_length=max_length,
        pattern=pattern,
        format=format,
        strip_whitespace=strip_whitespace,
        max_digits=max_digits,
        decimal_places=decimal_places,
        allow_inf_nan=allow_inf_nan,
        discriminator=discriminator,
    )


class _ValidatorDecoratorInfo:
    __slots__ = ("fields", "mode", "func")

    def __init__(self, fields: tuple[str, ...], mode: str, func: Any) -> None:
        self.fields = fields
        self.mode = mode
        self.func = func


class _SerializerDecoratorInfo:
    __slots__ = ("fields", "mode", "when_used", "func")

    def __init__(
        self,
        fields: tuple[str, ...],
        mode: str,
        when_used: str,
        func: Any,
    ) -> None:
        self.fields = fields
        self.mode = mode
        self.when_used = when_used
        self.func = func


class _ModelValidatorDecoratorInfo:
    __slots__ = ("mode", "func")

    def __init__(self, mode: str, func: Any) -> None:
        self.mode = mode
        self.func = func


class _ModelSerializerDecoratorInfo:
    __slots__ = ("mode", "when_used", "func")

    def __init__(self, mode: str, when_used: str, func: Any) -> None:
        self.mode = mode
        self.when_used = when_used
        self.func = func


class _ComputedFieldInfo:
    __slots__ = ("func", "alias", "repr")

    def __init__(
        self,
        func: Any,
        alias: str | None = None,
        repr: bool = True,
    ) -> None:
        self.func = func
        self.alias = alias
        self.repr = repr


def field_validator(
    *fields: str,
    mode: Literal["before", "after", "wrap", "plain"] = "after",
) -> Callable[[Callable[..., Any]], Callable[..., Any]]:
    """Register a field-level validator hook (`before`, `after`, `wrap`, or `plain`)."""
    if not fields:
        raise ValueError("field_validator requires at least one field name")
    if mode not in ("before", "after", "wrap", "plain"):
        raise ValueError(f"invalid validator mode {mode!r}")

    def decorator(func: Any) -> Any:
        raw = func.__func__ if isinstance(func, (classmethod, staticmethod)) else func
        setattr(raw, "__stury_field_validator__", _ValidatorDecoratorInfo(fields, mode, raw))
        return func

    return decorator


def model_validator(
    *,
    mode: Literal["before", "after", "wrap", "plain"] = "after",
) -> Callable[[Callable[..., Any]], Callable[..., Any]]:
    """Register a model-level validator hook (`before`, `after`, `wrap`, or `plain`)."""
    if mode not in ("before", "after", "wrap", "plain"):
        raise ValueError(f"invalid validator mode {mode!r}")

    def decorator(func: Any) -> Any:
        raw = func.__func__ if isinstance(func, (classmethod, staticmethod)) else func
        setattr(raw, "__stury_model_validator__", _ModelValidatorDecoratorInfo(mode, raw))
        return func

    return decorator


def field_serializer(
    *fields: str,
    mode: Literal["plain", "wrap"] = "plain",
    when_used: Literal["always", "json", "unless-none", "json-unless-none"] = "always",
) -> Callable[[Callable[..., Any]], Callable[..., Any]]:
    """Register a field-level serializer hook."""
    if not fields:
        raise ValueError("field_serializer requires at least one field name")
    if mode not in ("plain", "wrap"):
        raise ValueError(f"invalid serializer mode {mode!r}")
    if when_used not in ("always", "json", "unless-none", "json-unless-none"):
        raise ValueError(f"invalid when_used {when_used!r}")

    def decorator(func: Any) -> Any:
        if isinstance(func, classmethod):
            raise TypeError("@field_serializer does not support @classmethod; use an instance method or @staticmethod")
        raw = func.__func__ if isinstance(func, staticmethod) else func
        setattr(
            raw,
            "__stury_field_serializer__",
            _SerializerDecoratorInfo(fields, mode, when_used, raw),
        )
        return func

    return decorator


def model_serializer(
    *,
    mode: Literal["plain", "wrap"] = "plain",
    when_used: Literal["always", "json", "unless-none", "json-unless-none"] = "always",
) -> Callable[[Callable[..., Any]], Callable[..., Any]]:
    """Register a model-level serializer hook."""
    if mode not in ("plain", "wrap"):
        raise ValueError(f"invalid serializer mode {mode!r}")
    if when_used not in ("always", "json", "unless-none", "json-unless-none"):
        raise ValueError(f"invalid when_used {when_used!r}")

    def decorator(func: Any) -> Any:
        if isinstance(func, (classmethod, staticmethod)):
            raise TypeError("@model_serializer requires an instance method")
        setattr(
            func,
            "__stury_model_serializer__",
            _ModelSerializerDecoratorInfo(mode, when_used, func),
        )
        return func

    return decorator


class _ComputedProperty(property):
    """`property` subclass carrying `__stury_computed_field__` metadata."""


def computed_field(
    func: Callable[..., Any] | None = None,
    *,
    alias: str | None = None,
    repr: bool = True,
) -> Any:
    """Mark a method or `@property` as a computed field included in model dumps."""

    def wrap(target: Any) -> property:
        if isinstance(target, property):
            fget = target.fget
        else:
            fget = target
        prop = _ComputedProperty(fget)
        prop.__stury_computed_field__ = _ComputedFieldInfo(fget, alias=alias, repr=repr)  # type: ignore[attr-defined]
        return prop

    if func is not None:
        return wrap(func)
    return wrap


# ---- Spec compiler (Python typing -> dict AST for Rust `_compile_model`) ----

def _is_model_subclass(tp: Any) -> bool:
    return isinstance(tp, type) and issubclass(tp, Model) and tp is not Model


def _is_typed_dict(tp: Any) -> bool:
    return (
        isinstance(tp, type)
        and issubclass(tp, dict)
        and hasattr(tp, "__annotations__")
        and (hasattr(tp, "__total__") or hasattr(tp, "__required_keys__"))
    )


def _apply_field_constraints(spec: dict[str, Any], fi: FieldInfo | None) -> dict[str, Any]:
    if fi is None:
        return spec
    if fi.strict is not None:
        spec["strict"] = fi.strict
    if fi.gt is not None:
        spec["gt"] = float(fi.gt)
    if fi.ge is not None:
        spec["ge"] = float(fi.ge)
    if fi.lt is not None:
        spec["lt"] = float(fi.lt)
    if fi.le is not None:
        spec["le"] = float(fi.le)
    if fi.multiple_of is not None:
        spec["multiple_of"] = float(fi.multiple_of)
    if fi.min_length is not None:
        spec["min_length"] = int(fi.min_length)
    if fi.max_length is not None:
        spec["max_length"] = int(fi.max_length)
    if fi.pattern is not None:
        spec["pattern"] = fi.pattern
    if fi.format is not None:
        spec["format"] = fi.format
    if fi.strip_whitespace is not None:
        spec["strip_whitespace"] = fi.strip_whitespace
    if fi.max_digits is not None:
        spec["max_digits"] = int(fi.max_digits)
    if fi.decimal_places is not None:
        spec["decimal_places"] = int(fi.decimal_places)
    if fi.allow_inf_nan is not None:
        spec["allow_inf_nan"] = fi.allow_inf_nan
    return spec


def _local_scope_prefix(cls: type) -> str | None:
    qn = getattr(cls, "__qualname__", "")
    if not isinstance(qn, str):
        return None
    base_qn = qn.split("[", 1)[0]
    marker = "<locals>."
    idx = base_qn.rfind(marker)
    if idx == -1:
        return None
    return base_qn[: idx + len(marker)]


def _caller_scope_prefix(code: Any) -> str | None:
    co_qn = getattr(code, "co_qualname", None)
    if isinstance(co_qn, str):
        return f"{co_qn}.<locals>."
    co_name = getattr(code, "co_name", None)
    if isinstance(co_name, str):
        # Python 3.9/3.10 lack `code.co_qualname`; leading "." marks suffix matching.
        return f".{co_name}.<locals>."
    return None


def _match_local_scope_prefix(cls_prefix: str | None, scope_prefix: str) -> bool:
    if cls_prefix is None:
        return False
    if scope_prefix.startswith("."):
        return cls_prefix == scope_prefix[1:] or cls_prefix.endswith(scope_prefix)
    return cls_prefix == scope_prefix


def _same_local_scope(
    cls: type,
    origin_module: str | None,
    origin_prefix: str | None,
) -> bool:
    if origin_prefix is None:
        return True
    if getattr(cls, "__module__", None) != origin_module:
        return False
    return _match_local_scope_prefix(_local_scope_prefix(cls), origin_prefix)


def _is_out_of_scope_local(base: type, local_scope: tuple[str, str] | None) -> bool:
    return _local_scope_prefix(base) is not None and (
        local_scope is None or not _same_local_scope(base, local_scope[0], local_scope[1])
    )


def _caller_localns(
    cls: type,
    caller: Any,
    origin_prefix: str,
) -> tuple[dict[str, Any] | None, tuple[str, str] | None]:
    if caller is None:
        return None, None
    mod_name = caller.f_globals.get("__name__")
    scope_prefix = _caller_scope_prefix(caller.f_code)
    if (
        isinstance(mod_name, str)
        and scope_prefix is not None
        and mod_name == cls.__module__
        and _match_local_scope_prefix(origin_prefix, scope_prefix)
    ):
        return dict(caller.f_locals), (cls.__module__, origin_prefix)
    return None, None


def _scoped_localns(
    tp: Any,
    localns: dict[str, Any] | None,
    local_scope: tuple[str, str] | None,
) -> tuple[dict[str, Any] | None, tuple[str, str] | None]:
    if localns is None or local_scope is None:
        return localns, None
    if _same_local_scope(tp, local_scope[0], local_scope[1]):
        return localns, local_scope
    return None, None


def _extract_literal_discriminator(
    arm: Any,
    disc_name: str,
    localns: dict[str, Any] | None = None,
    local_scope: tuple[str, str] | None = None,
) -> str | None:
    if not _is_model_subclass(arm) and not dataclasses.is_dataclass(arm):
        return None
    hints = _resolve_hints(arm, localns=localns, local_scope=local_scope)
    disc_tp = hints.get(disc_name)
    if disc_tp is None:
        return None
    origin = typing.get_origin(disc_tp)
    if origin is typing.Literal:
        args = typing.get_args(disc_tp)
        if len(args) == 1:
            val = args[0]
            if isinstance(val, bool):
                return "true" if val else "false"
            return str(val)
    return None


def _substitute_typevars(tp: Any, mapping: dict[Any, Any]) -> Any:
    """Recursively substitute `TypeVar`s inside `tp` using `mapping`."""
    if not mapping:
        return tp
    try:
        if tp in mapping:
            return mapping[tp]
    except TypeError:
        pass
    origin = typing.get_origin(tp)
    if origin is None:
        return tp
    args = typing.get_args(tp)
    if not args:
        return tp
    if origin is typing.Annotated:
        new_base = _substitute_typevars(args[0], mapping)
        if new_base is args[0]:
            return tp
        return typing.Annotated[(new_base, *args[1:])]
    if origin is typing.Literal:
        return tp
    new_args = tuple(
        a if a is Ellipsis else _substitute_typevars(a, mapping)
        for a in args
    )
    if new_args == args:
        return tp
    if origin is typing.Union or (sys.version_info >= (3, 10) and origin is types.UnionType):
        return typing.Union[new_args]
    try:
        return origin[new_args]
    except TypeError:
        return tp


def _unwrap_annotated(
    tp: Any,
    typevars: dict[Any, Any] | None = None,
) -> tuple[Any, list[FieldInfo]]:
    """Substitute `typevars` and recursively unwrap nested `typing.Annotated`, returning `(base_tp, ann_fis)` innermost-to-outermost."""
    if typevars:
        tp = _substitute_typevars(tp, typevars)
    ann_fis: list[FieldInfo] = []
    cur = tp
    while typing.get_origin(cur) is typing.Annotated:
        args = typing.get_args(cur)
        outer_fis = [m for m in args[1:] if isinstance(m, FieldInfo)]
        ann_fis = outer_fis + ann_fis
        cur = args[0]
    return cur, ann_fis


_SCALAR_KINDS: dict[Any, str] = {
    bool: "bool",
    int: "int",
    float: "float",
    str: "str",
    bytes: "bytes",
    decimal.Decimal: "decimal",
    datetime.datetime: "datetime",
    datetime.date: "date",
    datetime.time: "time",
    datetime.timedelta: "timedelta",
    uuid.UUID: "uuid",
}
_COLLECTION_KINDS: dict[Any, str] = {
    list: "list",
    set: "set",
    frozenset: "frozenset",
}


def _type_to_spec(
    tp: Any,
    stack: dict[type, int],
    fi: FieldInfo | None = None,
    typevars: dict[Any, Any] | None = None,
    localns: dict[str, Any] | None = None,
    local_scope: tuple[str, str] | None = None,
) -> dict[str, Any]:
    if typevars:
        try:
            in_tv = tp in typevars
        except TypeError:
            in_tv = False
        if in_tv:
            sub = typevars[tp]
            remaining = {k: v for k, v in typevars.items() if k != tp}
            return _type_to_spec(
                sub,
                stack,
                fi=fi,
                typevars=remaining or None,
                localns=localns,
                local_scope=local_scope,
            )

    if tp is Any or tp is object:
        return {"kind": "any"}
    if tp is None or tp is type(None):
        return {"kind": "none"}

    # Exact type lookup avoids `bool` matching `int` and `datetime` matching `date`.
    if isinstance(tp, type):
        scalar_kind = _SCALAR_KINDS.get(tp)
        if scalar_kind is not None:
            return _apply_field_constraints({"kind": scalar_kind}, fi)
        if issubclass(tp, pathlib.PurePath):
            return _apply_field_constraints({"kind": "path"}, fi)

    if isinstance(tp, type) and issubclass(tp, enum.Enum):
        values = [m.value for m in tp]
        return {
            "kind": "enum",
            "enum_cls": tp,
            "values": values,
        }

    if _is_model_subclass(tp):
        if tp in stack:
            return {"kind": "self_ref", "ref_id": stack[tp]}
        child_localns, child_scope = _scoped_localns(tp, localns, local_scope)
        return _build_model_spec(
            tp, stack, localns=child_localns, local_scope=child_scope, typevars=typevars
        )

    if dataclasses.is_dataclass(tp) and isinstance(tp, type):
        if tp in stack:
            return {"kind": "self_ref", "ref_id": stack[tp]}
        child_localns, child_scope = _scoped_localns(tp, localns, local_scope)
        return _build_dataclass_spec(tp, stack, localns=child_localns, local_scope=child_scope)

    if _is_typed_dict(tp):
        if tp in stack:
            return {"kind": "self_ref", "ref_id": stack[tp]}
        child_localns, child_scope = _scoped_localns(tp, localns, local_scope)
        return _build_typed_dict_spec(tp, stack, localns=child_localns, local_scope=child_scope)

    origin = typing.get_origin(tp)
    args = typing.get_args(tp)

    if origin is typing.Annotated:
        base_tp = args[0]
        ann_fis = [m for m in args[1:] if isinstance(m, FieldInfo)]
        extras = [*ann_fis, fi] if fi is not None else ann_fis
        merged_fi = _merge_field_infos(extras)
        return _type_to_spec(
            base_tp, stack, fi=merged_fi, typevars=typevars, localns=localns, local_scope=local_scope
        )

    if origin is typing.Literal:
        return {"kind": "literal", "values": list(args)}

    coll_kind = _COLLECTION_KINDS.get(origin)
    if coll_kind is None and isinstance(tp, type):
        coll_kind = _COLLECTION_KINDS.get(tp)
    if coll_kind is not None:
        item_spec = (
            _type_to_spec(
                args[0], stack, typevars=typevars, localns=localns, local_scope=local_scope
            )
            if args
            else {"kind": "any"}
        )
        return _apply_field_constraints({"kind": coll_kind, "item": item_spec}, fi)

    if origin is tuple or tp is tuple:
        if tp is tuple or tp is typing.Tuple:
            return _apply_field_constraints(
                {"kind": "tuple", "items": [{"kind": "any"}], "variadic": True}, fi
            )
        if not args or args == ((),):
            return _apply_field_constraints(
                {"kind": "tuple", "items": [], "variadic": False}, fi
            )
        if len(args) == 2 and args[1] is Ellipsis:
            return _apply_field_constraints(
                {
                    "kind": "tuple",
                    "items": [
                        _type_to_spec(
                            args[0],
                            stack,
                            typevars=typevars,
                            localns=localns,
                            local_scope=local_scope,
                        )
                    ],
                    "variadic": True,
                },
                fi,
            )
        return _apply_field_constraints(
            {
                "kind": "tuple",
                "items": [
                    _type_to_spec(
                        a, stack, typevars=typevars, localns=localns, local_scope=local_scope
                    )
                    for a in args
                ],
                "variadic": False,
            },
            fi,
        )

    if origin is dict or tp is dict or origin is collections.abc.Mapping:
        k_spec = (
            _type_to_spec(
                args[0], stack, typevars=typevars, localns=localns, local_scope=local_scope
            )
            if len(args) >= 1
            else {"kind": "str"}
        )
        v_spec = (
            _type_to_spec(
                args[1], stack, typevars=typevars, localns=localns, local_scope=local_scope
            )
            if len(args) >= 2
            else {"kind": "any"}
        )
        return _apply_field_constraints({"kind": "dict", "key": k_spec, "value": v_spec}, fi)

    union_types: tuple[Any, ...] = (typing.Union,)
    if sys.version_info >= (3, 10):
        union_types = (typing.Union, types.UnionType)

    if origin in union_types:
        disc = fi.discriminator if fi is not None else None
        if disc is not None:
            tagged: list[tuple[str, dict[str, Any]]] = []
            all_ok = True
            for arm in args:
                arm_localns, arm_scope = _scoped_localns(arm, localns, local_scope)
                tag = _extract_literal_discriminator(
                    arm, disc, localns=arm_localns, local_scope=arm_scope
                )
                if tag is None:
                    all_ok = False
                    break
                tagged.append(
                    (
                        tag,
                        _type_to_spec(
                            arm, stack, typevars=typevars, localns=localns, local_scope=local_scope
                        ),
                    )
                )
            if all_ok and tagged:
                return {
                    "kind": "discriminated_union",
                    "discriminator": disc,
                    "variants": tagged,
                }
        return {
            "kind": "union",
            "variants": [
                _type_to_spec(a, stack, typevars=typevars, localns=localns, local_scope=local_scope)
                for a in args
            ],
        }

    # Fallback for string forward references unresolved during initial class definition.
    if isinstance(tp, (str, typing.ForwardRef)):
        return {"kind": "any"}

    return {"kind": "any"}


def _has_unresolved_refs(tp: Any) -> bool:
    if isinstance(tp, (str, typing.ForwardRef)):
        return True
    if isinstance(tp, list):
        return any(_has_unresolved_refs(a) for a in tp)
    origin = typing.get_origin(tp)
    if origin is None or origin is typing.Literal:
        return False
    args = typing.get_args(tp)
    if origin is typing.Annotated:
        return bool(args) and _has_unresolved_refs(args[0])
    return any(a is not Ellipsis and _has_unresolved_refs(a) for a in args)


def _own_annotations(base: type) -> dict[str, Any]:
    try:
        import annotationlib  # type: ignore[import-not-found]

        return dict(
            annotationlib.get_annotations(
                base,
                format=annotationlib.Format.FORWARDREF,
            )
        )
    except Exception:
        ann = base.__dict__.get("__annotations__")
        return dict(ann) if isinstance(ann, dict) else {}


def _seed_globalns(cls: type) -> dict[str, Any]:
    globalns: dict[str, Any] = {}
    mod = sys.modules.get(cls.__module__)
    if mod is not None:
        globalns.update(vars(mod))
    # Seed `globalns` only for names missing in user modules so `Model`'s own
    # `ClassVar` annotations don't trigger `NameError` under `from __future__ import annotations`.
    globalns.setdefault("ClassVar", ClassVar)
    globalns.setdefault("ConfigDict", ConfigDict)
    globalns.setdefault("FieldInfo", FieldInfo)
    globalns.setdefault("_CompiledModel", _CompiledModel)
    return globalns


def _eval_single_hint(
    raw_ann: Any,
    globalns: dict[str, Any],
    localns: dict[str, Any],
) -> Any:
    def _holder() -> None:
        pass

    _holder.__annotations__ = {"_": raw_ann}
    try:
        return typing.get_type_hints(
            _holder, globalns=globalns, localns=localns, include_extras=True
        )["_"]
    except Exception:
        return raw_ann


def _collect_ast_names(
    node: ast.AST,
    out: set[str],
    *,
    parse_str_consts: bool = True,
    depth: int = 0,
) -> None:
    if isinstance(node, ast.Name):
        out.add(node.id)
        return
    if isinstance(node, ast.Attribute):
        _collect_ast_names(
            node.value, out, parse_str_consts=parse_str_consts, depth=depth
        )
        return
    if isinstance(node, ast.Constant):
        if parse_str_consts and isinstance(node.value, str) and depth < 4:
            _collect_str_annotation_names(node.value, out, depth=depth + 1)
        return
    if isinstance(node, ast.Subscript):
        _collect_ast_names(
            node.value, out, parse_str_consts=parse_str_consts, depth=depth
        )
        base_name = (
            node.value.id
            if isinstance(node.value, ast.Name)
            else node.value.attr
            if isinstance(node.value, ast.Attribute)
            else None
        )
        if base_name == "Literal":
            _collect_ast_names(
                node.slice, out, parse_str_consts=False, depth=depth
            )
            return
        if (
            base_name == "Annotated"
            and isinstance(node.slice, ast.Tuple)
            and node.slice.elts
        ):
            _collect_ast_names(
                node.slice.elts[0],
                out,
                parse_str_consts=parse_str_consts,
                depth=depth,
            )
            for meta in node.slice.elts[1:]:
                _collect_ast_names(meta, out, parse_str_consts=False, depth=depth)
            return
        _collect_ast_names(
            node.slice, out, parse_str_consts=parse_str_consts, depth=depth
        )
        return
    if isinstance(node, ast.Call):
        for child in ast.iter_child_nodes(node):
            _collect_ast_names(child, out, parse_str_consts=False, depth=depth)
        return
    for child in ast.iter_child_nodes(node):
        _collect_ast_names(
            child, out, parse_str_consts=parse_str_consts, depth=depth
        )


def _collect_str_annotation_names(
    expr: str, out: set[str], *, depth: int = 0
) -> None:
    try:
        tree = ast.parse(expr, mode="eval")
    except (SyntaxError, ValueError):
        return
    _collect_ast_names(tree.body, out, parse_str_consts=True, depth=depth)


def _annotation_referenced_names(ann: Any) -> set[str]:
    names: set[str] = set()

    def _visit(tp: Any) -> None:
        if isinstance(tp, str):
            _collect_str_annotation_names(tp, names)
            return
        if isinstance(tp, typing.ForwardRef):
            arg = getattr(tp, "__forward_arg__", None)
            if isinstance(arg, str):
                _collect_str_annotation_names(arg, names)
            return
        if isinstance(tp, (list, tuple)):
            for item in tp:
                _visit(item)
            return
        origin = typing.get_origin(tp)
        if origin is None or origin is typing.Literal:
            return
        args = typing.get_args(tp)
        if origin is typing.Annotated:
            if args:
                _visit(args[0])
            return
        for arg in args:
            if arg is not Ellipsis:
                _visit(arg)

    _visit(ann)
    return names


def _can_use_fast_get_type_hints(
    cls: type,
    globalns: dict[str, Any],
    localns: dict[str, Any] | None,
    local_scope: tuple[str, str] | None,
) -> bool:
    cls_name_shadowed = (
        globalns.get(cls.__name__, cls) is not cls
        or builtins.__dict__.get(cls.__name__, cls) is not cls
        or (localns is not None and localns.get(cls.__name__, cls) is not cls)
    )
    for base in cls.__mro__:
        if base in (object, _ModelBase, Model):
            continue
        has_ann = bool(_own_annotations(base))
        if base.__module__ != cls.__module__ and has_ann:
            return False
        if (
            base is not cls
            and has_ann
            and (base.__name__ == cls.__name__ or cls_name_shadowed)
        ):
            return False
        if (
            _is_out_of_scope_local(base, local_scope)
            and isinstance(base.__dict__.get("__stury_resolved_hints__"), dict)
        ):
            return False
        if (
            local_scope is not None
            and base is not cls
            and has_ann
            and not _same_local_scope(base, local_scope[0], local_scope[1])
        ):
            return False
    return True


def _resolve_hints(
    cls: type,
    localns: dict[str, Any] | None = None,
    local_scope: tuple[str, str] | None = None,
) -> dict[str, Any]:
    explicit_ns = localns is not None and local_scope is None
    globalns = _seed_globalns(cls)
    merged_local: dict[str, Any] = dict(localns) if localns else {}
    merged_local[cls.__name__] = cls
    if _can_use_fast_get_type_hints(cls, globalns, localns, local_scope):
        try:
            return typing.get_type_hints(
                cls, globalns=globalns, localns=merged_local, include_extras=True
            )
        except Exception:
            pass

    # Per-base / per-field fallback when forward refs aren't in scope or bases span
    # different modules or lexical scopes (PEP 649 / 3.14-safe), consulting each Model's
    # cached `__stury_resolved_hints__` for out-of-scope local models or unresolved refs.
    out: dict[str, Any] = {}
    raw_anns: dict[str, Any] = {}
    for base in reversed(cls.__mro__):
        if base in (object, _ModelBase, Model):
            continue
        cached = base.__dict__.get("__stury_resolved_hints__")
        cached_dict = cached if isinstance(cached, dict) else None
        is_out_of_scope_local = _is_out_of_scope_local(base, local_scope)
        base_ann = _own_annotations(base)
        if base_ann:
            base_globalns = _seed_globalns(base)
            if local_scope is not None and not _same_local_scope(
                base, local_scope[0], local_scope[1]
            ):
                base_local: dict[str, Any] = {base.__name__: base}
            elif base is cls:
                base_local = dict(merged_local)
            else:
                base_local = dict(localns) if localns else {}
                base_local.setdefault(base.__name__, base)
            for fname, raw_ann in base_ann.items():
                raw_anns[fname] = raw_ann
                if (
                    is_out_of_scope_local
                    and cached_dict is not None
                    and fname in cached_dict
                    and not _has_unresolved_refs(cached_dict[fname])
                    and not (
                        explicit_ns
                        and localns
                        and not _annotation_referenced_names(raw_ann).isdisjoint(localns)
                    )
                ):
                    out[fname] = cached_dict[fname]
                    continue
                resolved = _eval_single_hint(raw_ann, base_globalns, base_local)
                if (
                    _has_unresolved_refs(resolved)
                    and cached_dict is not None
                    and fname in cached_dict
                ):
                    cached_val = cached_dict[fname]
                    if not _has_unresolved_refs(cached_val):
                        resolved = cached_val
                out[fname] = resolved
        if cached_dict is not None:
            for fname, cur_val in list(out.items()):
                if fname in base_ann or fname not in cached_dict:
                    continue
                use_inherited_cache = is_out_of_scope_local and not (
                    explicit_ns
                    and localns
                    and fname in raw_anns
                    and not _annotation_referenced_names(raw_anns[fname]).isdisjoint(localns)
                )
                if not (use_inherited_cache or _has_unresolved_refs(cur_val)):
                    continue
                cached_val = cached_dict[fname]
                if not _has_unresolved_refs(cached_val):
                    out[fname] = cached_val
    return out


def _takes_first_arg(attr: Any, raw: Any, mode: str, first_name: str, allow_classmethod: bool) -> bool:
    if allow_classmethod and isinstance(attr, classmethod):
        return True
    if isinstance(attr, staticmethod):
        return False
    needed = 3 if mode == "wrap" else 2
    try:
        sig = inspect.signature(raw)
        params = [
            p
            for p in sig.parameters.values()
            if p.kind in (inspect.Parameter.POSITIONAL_ONLY, inspect.Parameter.POSITIONAL_OR_KEYWORD)
        ]
        if params and params[0].name == first_name:
            return True
        return sum(1 for p in params if p.default is inspect.Parameter.empty) >= needed
    except (TypeError, ValueError):
        return False


def _validator_takes_cls(attr: Any, raw: Any, mode: str) -> bool:
    return _takes_first_arg(attr, raw, mode, "cls", True)


def _serializer_takes_self(attr: Any, raw: Any, mode: str) -> bool:
    return _takes_first_arg(attr, raw, mode, "self", False)


def _collect_decorators(
    cls: type,
) -> tuple[
    dict[str, list[dict[str, Any]]],
    dict[str, dict[str, Any]],
    list[dict[str, Any]],
    list[dict[str, Any]],
    list[dict[str, Any]],
]:
    field_validators: dict[str, list[dict[str, Any]]] = {}
    field_serializers: dict[str, dict[str, Any]] = {}
    model_validators: list[dict[str, Any]] = []
    model_serializers: list[dict[str, Any]] = []
    computed_by_name: dict[str, dict[str, Any]] = {}

    for base in reversed(cls.__mro__):
        if base is object or base is _ModelBase or base is Model:
            continue
        for attr_name, val in base.__dict__.items():
            raw = val.__func__ if isinstance(val, (classmethod, staticmethod)) else val
            fv: _ValidatorDecoratorInfo | None = getattr(raw, "__stury_field_validator__", None)
            if fv is not None:
                takes_cls = _validator_takes_cls(val, fv.func, fv.mode)
                for fname in fv.fields:
                    field_validators.setdefault(fname, []).append(
                        {"mode": fv.mode, "fn": fv.func, "takes_cls": takes_cls}
                    )
            fs: _SerializerDecoratorInfo | None = getattr(raw, "__stury_field_serializer__", None)
            if fs is not None:
                if isinstance(val, classmethod):
                    raise TypeError("@field_serializer does not support @classmethod; use an instance method or @staticmethod")
                takes_self = _serializer_takes_self(val, fs.func, fs.mode)
                for fname in fs.fields:
                    field_serializers[fname] = {
                        "mode": fs.mode,
                        "when_used": fs.when_used,
                        "fn": fs.func,
                        "takes_self": takes_self,
                    }
            mv: _ModelValidatorDecoratorInfo | None = getattr(raw, "__stury_model_validator__", None)
            if mv is not None:
                takes_cls = _validator_takes_cls(val, mv.func, mv.mode)
                model_validators.append({"mode": mv.mode, "fn": mv.func, "takes_cls": takes_cls})
            ms: _ModelSerializerDecoratorInfo | None = getattr(raw, "__stury_model_serializer__", None)
            if ms is not None:
                if isinstance(val, (classmethod, staticmethod)):
                    raise TypeError("@model_serializer requires an instance method")
                model_serializers.append({
                    "mode": ms.mode,
                    "when_used": ms.when_used,
                    "fn": ms.func,
                })
            cf: _ComputedFieldInfo | None = getattr(val, "__stury_computed_field__", None)
            if cf is not None:
                computed_by_name[attr_name] = {
                    "name": attr_name,
                    "alias": cf.alias,
                    "fn": cf.func,
                }
    return field_validators, field_serializers, model_validators, model_serializers, list(computed_by_name.values())


def _build_model_spec(
    cls: type[Model],
    stack: dict[type, int],
    localns: dict[str, Any] | None = None,
    local_scope: tuple[str, str] | None = None,
    typevars: dict[Any, Any] | None = None,
    out_fields: dict[str, FieldInfo] | None = None,
    out_hints: dict[str, Any] | None = None,
) -> dict[str, Any]:
    ref_id = len(stack)
    stack[cls] = ref_id
    try:
        cfg: dict[str, Any] = dict(getattr(cls, "model_config", {}) or {})
        cfg.setdefault("frozen", False)
        cfg.setdefault("extra", "ignore")
        cfg.setdefault("duplicate_keys", "last")
        cfg["name"] = cls.__name__

        cls_localns, cls_scope = _scoped_localns(cls, localns, local_scope)
        hints = _resolve_hints(cls, localns=cls_localns, local_scope=cls_scope)
        fvals, fsers, mvals, msers, comp = _collect_decorators(cls)
        raw_fields_meta: dict[str, FieldInfo] = getattr(cls, "__stury_raw_fields__", {})

        cls_tv = getattr(cls, "__stury_typevars__", None)
        merged_tv: dict[Any, Any] | None = None
        if cls_tv or typevars:
            merged_tv = dict(typevars) if typevars else {}
            if cls_tv:
                for k, v in cls_tv.items():
                    merged_tv[k] = _substitute_typevars(v, typevars) if typevars else v

        fields_spec: list[dict[str, Any]] = []
        for fname, ftype in hints.items():
            if fname.startswith("_") or fname in ("model_config",):
                continue
            if _is_classvar_annotation(ftype):
                continue
            if out_hints is not None:
                out_hints[fname] = ftype
            base_tp, ann_fis = _unwrap_annotated(ftype, typevars=merged_tv)
            assigned_fi = raw_fields_meta.get(fname)
            if ann_fis:
                extras = [*ann_fis, assigned_fi] if assigned_fi is not None else ann_fis
                fi = _merge_field_infos(extras)
            else:
                fi = assigned_fi
            if fi is None:
                fi = FieldInfo()
            if out_fields is not None:
                out_fields[fname] = fi
            node_spec = _type_to_spec(
                base_tp,
                stack,
                fi=fi,
                typevars=merged_tv,
                localns=cls_localns,
                local_scope=cls_scope,
            )
            f_entry: dict[str, Any] = {
                "name": fname,
                "type": node_spec,
                "aliases": fi._alias_paths(),
                "serialization_alias": (
                    fi.serialization_alias if fi.serialization_alias is not None else fi.alias
                ),
                "validators": fvals.get(fname, []) + fvals.get("*", []),
                "serializer": fsers.get(fname),
                "exclude": fi.exclude,
                "title": fi.title,
                "description": fi.description,
            }
            if fi.default_factory is not None:
                f_entry["default_kind"] = "factory"
                f_entry["default_factory"] = fi.default_factory
            elif fi.default is not _MISSING:
                f_entry["default_kind"] = "value"
                f_entry["default_value"] = fi.default
            else:
                f_entry["default_kind"] = "required"
            fields_spec.append(f_entry)

        return {
            "kind": "struct",
            "name": cls.__name__,
            "cls": cls,
            "config": cfg,
            "fields": fields_spec,
            "model_validators": mvals,
            "model_serializers": msers,
            "computed_fields": comp,
            "is_dataclass": False,
            "is_typed_dict": False,
        }
    finally:
        stack.pop(cls, None)


def _build_dataclass_spec(
    cls: type,
    stack: dict[type, int],
    localns: dict[str, Any] | None = None,
    local_scope: tuple[str, str] | None = None,
) -> dict[str, Any]:
    ref_id = len(stack)
    stack[cls] = ref_id
    try:
        cls_localns, cls_scope = _scoped_localns(cls, localns, local_scope)
        hints = _resolve_hints(cls, localns=cls_localns, local_scope=cls_scope)
        fields_spec: list[dict[str, Any]] = []
        for f in dataclasses.fields(cls):
            if not f.init:
                continue
            ftype = hints.get(f.name, f.type)
            entry: dict[str, Any] = {
                "name": f.name,
                "type": _type_to_spec(ftype, stack, localns=cls_localns, local_scope=cls_scope),
            }
            if f.default_factory is not dataclasses.MISSING:  # type: ignore[misc]
                entry["default_kind"] = "factory"
                entry["default_factory"] = f.default_factory
            elif f.default is not dataclasses.MISSING:
                entry["default_kind"] = "value"
                entry["default_value"] = f.default
            else:
                entry["default_kind"] = "required"
            fields_spec.append(entry)
        return {
            "kind": "struct",
            "name": cls.__name__,
            "cls": cls,
            "config": {"name": cls.__name__, "frozen": False, "extra": "ignore", "duplicate_keys": "last"},
            "fields": fields_spec,
            "is_dataclass": True,
            "is_typed_dict": False,
        }
    finally:
        stack.pop(cls, None)


def _build_typed_dict_spec(
    cls: type,
    stack: dict[type, int],
    localns: dict[str, Any] | None = None,
    local_scope: tuple[str, str] | None = None,
) -> dict[str, Any]:
    ref_id = len(stack)
    stack[cls] = ref_id
    try:
        cls_localns, cls_scope = _scoped_localns(cls, localns, local_scope)
        hints = _resolve_hints(cls, localns=cls_localns, local_scope=cls_scope)
        req_keys: frozenset[str] = getattr(
            cls,
            "__required_keys__",
            frozenset(hints.keys()) if getattr(cls, "__total__", True) else frozenset(),
        )
        fields_spec: list[dict[str, Any]] = []
        for fname, ftype in hints.items():
            # Unwrap `typing.Required[T]` / `typing.NotRequired[T]` on TypedDict fields.
            inner_tp = ftype
            is_req = fname in req_keys
            origin = typing.get_origin(ftype)
            targs = typing.get_args(ftype)
            req_cls = getattr(typing, "Required", None)
            not_req_cls = getattr(typing, "NotRequired", None)
            if req_cls is not None and origin is req_cls and targs:
                inner_tp = targs[0]
                is_req = True
            elif not_req_cls is not None and origin is not_req_cls and targs:
                inner_tp = targs[0]
                is_req = False
            entry: dict[str, Any] = {
                "name": fname,
                "type": _type_to_spec(inner_tp, stack, localns=cls_localns, local_scope=cls_scope),
                "default_kind": "required" if is_req else "omit",
            }
            fields_spec.append(entry)
        return {
            "kind": "struct",
            "name": cls.__name__,
            "config": {"name": cls.__name__, "frozen": False, "extra": "ignore", "duplicate_keys": "last"},
            "fields": fields_spec,
            "is_dataclass": False,
            "is_typed_dict": True,
        }
    finally:
        stack.pop(cls, None)


# ---- Field descriptor backed by Rust `_ModelBase` slots ----

class _SlotDescriptor:
    __slots__ = ("idx", "name", "field_frozen")

    def __init__(self, idx: int, name: str, field_frozen: bool) -> None:
        self.idx = idx
        self.name = name
        self.field_frozen = field_frozen

    def __get__(self, instance: Any, owner: type | None = None) -> Any:
        if instance is None:
            return self
        return instance._stury_get_slot(self.idx)

    def __set__(self, instance: Any, value: Any) -> None:
        instance._stury_set_slot(self.idx, value, self.field_frozen)

    def __delete__(self, instance: Any) -> None:
        if instance._stury_is_frozen() or self.field_frozen:
            raise AttributeError("model instance is frozen")
        raise AttributeError(f"cannot delete field {self.name!r}")


_MODEL_LOCK = threading.RLock()
_GENERIC_CACHE: weakref.WeakValueDictionary[tuple[type, tuple[Any, ...]], type] = (
    weakref.WeakValueDictionary()
)


class ModelMeta(type):
    """Metaclass compiling `stury.Model` subclasses into atomic `_CompiledModel` generations."""

    def __new__(
        mcs,
        name: str,
        bases: tuple[type, ...],
        namespace: dict[str, Any],
        **kwargs: Any,
    ) -> ModelMeta:
        # Merge inherited `model_config` dictionaries.
        merged_cfg: dict[str, Any] = {}
        inherited_fields: dict[str, FieldInfo] = {}
        for base in reversed(bases):
            base_cfg = getattr(base, "model_config", None)
            if isinstance(base_cfg, dict):
                merged_cfg.update(base_cfg)
            base_fields = getattr(base, "__stury_raw_fields__", None)
            if isinstance(base_fields, dict):
                inherited_fields.update(base_fields)
        own_cfg = namespace.get("model_config")
        if isinstance(own_cfg, dict):
            merged_cfg.update(own_cfg)
        merged_cfg.setdefault("frozen", False)
        merged_cfg.setdefault("extra", "ignore")
        merged_cfg.setdefault("duplicate_keys", "last")
        namespace["model_config"] = merged_cfg

        # Extract `FieldInfo` / bare default values from class namespace (PEP 649 / 3.14-safe).
        own_ann: dict[str, Any] = _extract_namespace_annotations(namespace)
        fields_meta: dict[str, FieldInfo] = dict(inherited_fields)
        for fname in list(inherited_fields.keys()):
            if fname in namespace and fname not in own_ann:
                raw_default = namespace[fname]
                if isinstance(raw_default, FieldInfo):
                    fields_meta[fname] = raw_default
                    del namespace[fname]
                elif not isinstance(raw_default, (classmethod, staticmethod, property, types.FunctionType)):
                    fields_meta[fname] = FieldInfo(default=raw_default)
                    del namespace[fname]
        for fname in list(own_ann.keys()):
            if fname.startswith("_") or fname == "model_config":
                continue
            if _is_classvar_annotation(own_ann[fname]):
                continue
            if fname in namespace:
                raw_default = namespace[fname]
                if isinstance(raw_default, FieldInfo):
                    fields_meta[fname] = raw_default
                else:
                    fields_meta[fname] = FieldInfo(default=raw_default)
                del namespace[fname]
            else:
                # Re-annotating a field without a default explicitly drops any inherited default.
                fields_meta[fname] = FieldInfo()
        namespace["__stury_raw_fields__"] = fields_meta
        namespace["__stury_fields__"] = dict(fields_meta)

        cls = super().__new__(mcs, name, bases, namespace, **kwargs)
        if any(isinstance(b, ModelMeta) for b in bases):
            localns: dict[str, Any] | None = None
            local_scope: tuple[str, str] | None = None
            origin_prefix = _local_scope_prefix(cls)
            if origin_prefix is not None:
                frame = inspect.currentframe()
                caller: Any = None
                try:
                    caller = frame.f_back if frame is not None else None
                    localns, local_scope = _caller_localns(cls, caller, origin_prefix)
                finally:
                    del frame, caller
            cls._compile_and_install(localns=localns, local_scope=local_scope)  # type: ignore[attr-defined]
        return cls


def _merge_field_infos(extras: list[FieldInfo]) -> FieldInfo | None:
    if not extras:
        return None
    merged = FieldInfo()
    for fi in extras:
        if fi.alias is not None:
            merged.alias = fi.alias
            if fi.validation_alias is None:
                merged.validation_alias = None
            if fi.serialization_alias is None:
                merged.serialization_alias = None
        for attr in (
            "validation_alias",
            "serialization_alias",
            "title",
            "description",
            "frozen",
            "strict",
            "gt",
            "ge",
            "lt",
            "le",
            "multiple_of",
            "min_length",
            "max_length",
            "pattern",
            "format",
            "strip_whitespace",
            "max_digits",
            "decimal_places",
            "allow_inf_nan",
            "discriminator",
        ):
            val = getattr(fi, attr)
            if val is not None:
                setattr(merged, attr, val)
        if fi.default is not _MISSING:
            merged.default = fi.default
            merged.default_factory = None
        if fi.default_factory is not None:
            merged.default_factory = fi.default_factory
            merged.default = _MISSING
        if fi._exclude_set:
            merged.exclude = fi.exclude
            merged._exclude_set = True
        if fi._repr_set:
            merged.repr = fi.repr
            merged._repr_set = True
    return merged


def _is_classvar_annotation(tp: Any) -> bool:
    if tp is ClassVar or typing.get_origin(tp) is ClassVar:
        return True
    if isinstance(tp, str):
        s = tp.strip()
        return (
            s == "ClassVar"
            or s == "typing.ClassVar"
            or s.startswith("ClassVar[")
            or s.startswith("typing.ClassVar[")
        )
    return False


def _extract_namespace_annotations(namespace: dict[str, Any]) -> dict[str, Any]:
    ann = namespace.get("__annotations__")
    if isinstance(ann, dict):
        return ann
    try:
        import annotationlib  # type: ignore[import-not-found]

        annotate = annotationlib.get_annotate_from_class_namespace(namespace)
        if annotate is not None:
            return dict(
                annotationlib.call_annotate_function(
                    annotate,
                    annotationlib.Format.FORWARDREF,
                )
            )
    except Exception:
        return {}
    return {}


class Model(_ModelBase, metaclass=ModelMeta):
    """High-performance typed model backed by Rust `_ModelBase` and `_CompiledModel`."""

    model_config: ClassVar[ConfigDict] = {"frozen": False, "extra": "ignore", "duplicate_keys": "last"}
    __stury_raw_fields__: ClassVar[dict[str, FieldInfo]] = {}
    __stury_fields__: ClassVar[dict[str, FieldInfo]] = {}
    __stury_resolved_hints__: ClassVar[dict[str, Any]] = {}
    __stury_compiled__: ClassVar[_CompiledModel | None] = None
    __stury_field_order__: ClassVar[tuple[str, ...]] = ()
    __stury_field_index__: ClassVar[dict[str, int]] = {}
    __stury_computed_names__: ClassVar[tuple[str, ...]] = ()

    @classmethod
    def __class_getitem__(cls, params: Any) -> Any:
        if not isinstance(params, tuple):
            params = (params,)
        key = (cls, params)
        with _MODEL_LOCK:
            cached = _GENERIC_CACHE.get(key)
            if cached is not None:
                return cached
            type_params = getattr(cls, "__parameters__", ())
            if not type_params:
                return cls
            mapping = dict(zip(type_params, params))
            param_names = ", ".join(getattr(p, "__name__", repr(p)) for p in params)
            sub_name = f"{cls.__name__}[{param_names}]"
            ns: dict[str, Any] = {
                "__module__": cls.__module__,
                "__qualname__": f"{cls.__qualname__}[{param_names}]",
                "__stury_typevars__": mapping,
            }
            sub = ModelMeta(sub_name, (cls,), ns)
            _GENERIC_CACHE[key] = sub
            return sub

    def __new__(cls, *_args: Any, **_kwargs: Any) -> Any:
        # Always derive frozenness from class config so a field named `is_frozen` never collides.
        return _ModelBase.__new__(cls, bool(cls.model_config.get("frozen", False)))

    @classmethod
    def _compile_and_install(
        cls,
        localns: dict[str, Any] | None = None,
        local_scope: tuple[str, str] | None = None,
    ) -> None:
        with _MODEL_LOCK:
            resolved_fields: dict[str, FieldInfo] = {}
            resolved_hints: dict[str, Any] = {}
            spec = _build_model_spec(
                cls,
                {},
                localns=localns,
                local_scope=local_scope,
                out_fields=resolved_fields,
                out_hints=resolved_hints,
            )
            compiled = _compile_model(spec)
            field_names = tuple(f["name"] for f in spec["fields"])
            field_index = {name: i for i, name in enumerate(field_names)}
            comp_names = tuple(c["name"] for c in spec["computed_fields"])

            # Install Rust-slot descriptors for every field.
            for i, fname in enumerate(field_names):
                fi = resolved_fields.get(fname)
                f_frozen = bool(fi.frozen) if fi is not None and fi.frozen is not None else False
                setattr(cls, fname, _SlotDescriptor(i, fname, f_frozen))

            # Atomically swap the single-generation `_CompiledModel` reference!
            cls.__stury_fields__ = resolved_fields
            cls.__stury_resolved_hints__ = resolved_hints
            cls.__stury_field_order__ = field_names
            cls.__stury_field_index__ = field_index
            cls.__stury_computed_names__ = comp_names
            cls.__stury_compiled__ = compiled

    @classmethod
    def model_rebuild(cls, *, _types_namespace: dict[str, Any] | None = None) -> None:
        """Recompile this model atomically after forward references become available."""
        localns = _types_namespace
        local_scope: tuple[str, str] | None = None
        if localns is None:
            origin_prefix = _local_scope_prefix(cls)
            if origin_prefix is not None:
                frame = inspect.currentframe()
                caller: Any = None
                try:
                    caller = frame.f_back if frame is not None else None
                    localns, local_scope = _caller_localns(cls, caller, origin_prefix)
                finally:
                    del frame, caller
        cls._compile_and_install(localns=localns, local_scope=local_scope)

    def __init__(self, **data: Any) -> None:
        compiled = type(self).__stury_compiled__
        if compiled is None:
            raise RuntimeError(f"{type(self).__name__} is not compiled")
        validated = _validate_python(compiled, data)
        # Copy populated Rust state onto `self`.
        self._stury_restore_state(
            validated._stury_snapshot_slots(),
            validated._stury_fields_set_indices(),
            validated._stury_get_extra(),
            compiled,
        )

    def __setattr__(self, name: str, value: Any) -> None:
        if name in type(self).__stury_field_index__:
            desc = getattr(type(self), name)
            desc.__set__(self, value)
            return
        if self._stury_is_frozen():
            raise AttributeError("model instance is frozen")
        cfg = type(self).model_config
        if cfg.get("extra") == "allow":
            self._stury_set_extra_item(name, value)
            return
        if cfg.get("extra") == "forbid":
            raise ValueError(f"extra field {name!r} is forbidden")
        super().__setattr__(name, value)

    def __getattr__(self, name: str) -> Any:
        extra = self._stury_get_extra()
        if extra is not None and name in extra:
            return extra[name]
        raise AttributeError(f"{type(self).__name__!r} object has no attribute {name!r}")

    @classmethod
    def model_validate(
        cls: type[M],
        obj: Any,
        *,
        strict: bool | None = None,
    ) -> M:
        """Validate a Python dict or object into an instance of `cls`."""
        compiled = cls.__stury_compiled__
        assert compiled is not None
        return _validate_python(compiled, obj, strict=strict)  # type: ignore[no-any-return]

    @classmethod
    def model_validate_json(cls: type[M], data: bytes | bytearray | memoryview | str) -> M:
        """Validate strict RFC 8259 JSON directly into an instance of `cls` via the `DemandSink` JSON path."""
        compiled = cls.__stury_compiled__
        assert compiled is not None
        return _validate_json(compiled, data)  # type: ignore[no-any-return]

    @classmethod
    def model_validate_bytes(
        cls: type[M],
        data: bytes | bytearray | memoryview | str,
        format: str | None = None,
        *,
        options: dict[str, Any] | None = None,
    ) -> M:
        """Validate bytes in any supported format (`json`, `yaml`, `toml`, `xml`, `cbor`, etc.)."""
        compiled = cls.__stury_compiled__
        assert compiled is not None
        return _validate_bytes(compiled, data, format, options=options)  # type: ignore[no-any-return]

    @classmethod
    def model_validate_many(
        cls: type[M],
        source: Any,
        format: str | None = None,
        *,
        options: dict[str, Any] | None = None,
    ) -> list[M]:
        """Validate multiple records from NDJSON/RFC 7464/JSON array/Arrow `Table`/`RecordBatch`."""
        compiled = cls.__stury_compiled__
        assert compiled is not None
        return _validate_many(compiled, source, format, options=options)  # type: ignore[no-any-return]

    @classmethod
    def iter_validate(
        cls: type[M],
        source: Any,
        format: str | None = None,
        *,
        options: dict[str, Any] | None = None,
    ) -> Iterator[M]:
        """Yield validated instances lazily from `source`."""
        compiled = cls.__stury_compiled__
        assert compiled is not None
        _check_read_options(options)
        if isinstance(source, RecordBatchStream):
            for rb in source:
                yield from _validate_many(compiled, rb, format, options=options)
            return
        yield from cls.model_validate_many(source, format, options=options)

    def model_dump(
        self,
        *,
        mode: Literal["python", "json"] = "python",
        by_alias: bool = False,
        exclude_unset: bool = False,
        exclude_none: bool = False,
        exclude_defaults: bool = False,
        include: set[str] | None = None,
        exclude: set[str] | None = None,
    ) -> dict[str, Any]:
        """Dump this model instance into a Python dictionary."""
        return _dump_model_py(
            self,
            by_alias=by_alias,
            exclude_unset=exclude_unset,
            exclude_none=exclude_none,
            exclude_defaults=exclude_defaults,
            json_mode=(mode == "json"),
            include=include,
            exclude=exclude,
        )

    def model_dump_json(
        self,
        *,
        by_alias: bool = False,
        exclude_unset: bool = False,
        exclude_none: bool = False,
        exclude_defaults: bool = False,
        allow_inf_nan: bool = True,
        include: set[str] | None = None,
        exclude: set[str] | None = None,
    ) -> str:
        """Serialize this model instance as a UTF-8 JSON string (preserving exact Decimal & big int)."""
        raw = self.model_dump_bytes(
            "json",
            by_alias=by_alias,
            exclude_unset=exclude_unset,
            exclude_none=exclude_none,
            exclude_defaults=exclude_defaults,
            allow_inf_nan=allow_inf_nan,
            include=include,
            exclude=exclude,
        )
        return raw.decode("utf-8")

    def model_dump_bytes(
        self,
        format: str = "json",
        *,
        by_alias: bool = False,
        exclude_unset: bool = False,
        exclude_none: bool = False,
        exclude_defaults: bool = False,
        compact: bool = True,
        allow_inf_nan: bool = True,
        include: set[str] | None = None,
        exclude: set[str] | None = None,
    ) -> bytes:
        """Serialize this model instance to bytes in `format`."""
        return _dump_model_bytes(
            self,
            format,
            by_alias=by_alias,
            exclude_unset=exclude_unset,
            exclude_none=exclude_none,
            exclude_defaults=exclude_defaults,
            compact=compact,
            allow_inf_nan=allow_inf_nan,
            include=include,
            exclude=exclude,
        )

    @classmethod
    def model_json_schema(cls) -> dict[str, Any]:
        """Return the Draft 2020-12 JSON Schema dict for this model."""
        import json

        compiled = cls.__stury_compiled__
        assert compiled is not None
        return json.loads(compiled.json_schema())  # type: ignore[no-any-return]

    def model_copy(self: M, *, update: dict[str, Any] | None = None, deep: bool = False) -> M:
        """Return a shallow or deep copy of this model with optional field updates."""
        import copy

        slots = self._stury_snapshot_slots()
        if deep:
            slots = [copy.deepcopy(s) for s in slots]
        idx_map = type(self).__stury_field_index__
        fset = set(self._stury_fields_set_indices())
        extra = self._stury_get_extra()
        new_extra = copy.deepcopy(extra) if (deep and extra is not None) else (dict(extra) if extra is not None else None)
        if update:
            for k, v in update.items():
                if k in idx_map:
                    slots[idx_map[k]] = v
                    fset.add(idx_map[k])
                elif new_extra is not None:
                    new_extra[k] = v
                else:
                    new_extra = {k: v}
        dup = _ModelBase.__new__(type(self), self._stury_is_frozen())
        dup._stury_restore_state(slots, sorted(fset), new_extra, self._stury_compiled())
        return dup

    @classmethod
    def model_fields(cls) -> dict[str, FieldInfo]:
        return dict(cls.__stury_fields__)

    @property
    def model_fields_set(self) -> set[str]:
        order = type(self).__stury_field_order__
        return {order[i] for i in self._stury_fields_set_indices() if i < len(order)}

    @property
    def model_extra(self) -> dict[str, Any] | None:
        return self._stury_get_extra()

    @classmethod
    def model_computed_fields(cls) -> tuple[str, ...]:
        return cls.__stury_computed_names__

    def __eq__(self, other: object) -> bool:
        if type(self) is not type(other):
            return NotImplemented
        if self._stury_snapshot_slots() != other._stury_snapshot_slots():  # type: ignore[attr-defined]
            return False
        return (self._stury_get_extra() or {}) == (other._stury_get_extra() or {})  # type: ignore[attr-defined]

    def __hash__(self) -> int:
        if not self._stury_is_frozen():
            raise TypeError(f"unhashable type: {type(self).__name__!r} (set frozen=True)")
        return hash((type(self), tuple(self._stury_snapshot_slots())))

    def __repr__(self) -> str:
        order = type(self).__stury_field_order__
        slots = self._stury_snapshot_slots()
        fields_meta = type(self).__stury_fields__
        parts = []
        for i, name in enumerate(order):
            fi = fields_meta.get(name)
            if fi is not None and not fi.repr:
                continue
            val = slots[i] if i < len(slots) else None
            parts.append(f"{name}={val!r}")
        for name in type(self).__stury_computed_names__:
            prop = getattr(type(self), name, None)
            cf: _ComputedFieldInfo | None = getattr(prop, "__stury_computed_field__", None)
            if cf is not None and not cf.repr:
                continue
            parts.append(f"{name}={getattr(self, name)!r}")
        extra = self._stury_get_extra()
        if extra:
            for k, v in extra.items():
                parts.append(f"{k}={v!r}")
        return f"{type(self).__name__}({', '.join(parts)})"

    def __reduce__(self) -> tuple[Any, tuple[type[Model], bool], dict[str, Any]]:
        return (_reconstruct_model, (type(self), self._stury_is_frozen()), self.__getstate__())

    def __getstate__(self) -> dict[str, Any]:
        return {
            "slots": self._stury_snapshot_slots(),
            "fields_set": self._stury_fields_set_indices(),
            "extra": self._stury_get_extra(),
        }

    def __setstate__(self, state: dict[str, Any]) -> None:
        self._stury_restore_state(
            state["slots"],
            state["fields_set"],
            state["extra"],
            type(self).__stury_compiled__,
        )


def _reconstruct_model(cls: type[Model], is_frozen: bool) -> Model:
    return _ModelBase.__new__(cls, is_frozen)  # type: ignore[no-any-return]


class TypeAdapter(Generic[T]):
    """Validate, serialize, and generate JSON Schema for any Python type annotation."""

    def __init__(self, tp: Any) -> None:
        self._type = tp
        localns: dict[str, Any] | None = None
        local_scope: tuple[str, str] | None = None
        frame = inspect.currentframe()
        caller: Any = None
        try:
            caller = frame.f_back if frame is not None else None
            if caller is not None and caller.f_code.co_name != "<module>":
                mod_name = caller.f_globals.get("__name__")
                scope_prefix = _caller_scope_prefix(caller.f_code)
                if isinstance(mod_name, str) and scope_prefix is not None:
                    localns = dict(caller.f_locals)
                    local_scope = (mod_name, scope_prefix)
        finally:
            del frame, caller
        spec = _type_to_spec(tp, {}, localns=localns, local_scope=local_scope)
        self._compiled: _CompiledModel = _compile_model(spec)

    def validate_python(self, obj: Any, *, strict: bool | None = None) -> T:
        return _validate_python(self._compiled, obj, strict=strict)  # type: ignore[no-any-return]

    def validate_json(self, data: bytes | bytearray | memoryview | str) -> T:
        return _validate_json(self._compiled, data)  # type: ignore[no-any-return]

    def validate_bytes(
        self,
        data: bytes | bytearray | memoryview | str,
        format: str | None = None,
        *,
        options: dict[str, Any] | None = None,
    ) -> T:
        return _validate_bytes(self._compiled, data, format, options=options)  # type: ignore[no-any-return]

    def dump_python(self, obj: T) -> Any:
        return _dump_model_py(obj)

    def dump_json(self, obj: T) -> str:
        return self.dump_bytes(obj, "json").decode("utf-8")

    def dump_bytes(self, obj: T, format: str = "json") -> bytes:
        return _dump_model_bytes(obj, format)

    def json_schema(self) -> dict[str, Any]:
        import json

        return json.loads(self._compiled.json_schema())  # type: ignore[no-any-return]
