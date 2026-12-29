"""PEP 484 type stubs for `stury.models`."""

from __future__ import annotations

from typing import (
    Any,
    Callable,
    ClassVar,
    Generic,
    Iterator,
    Literal,
    TypedDict,
    TypeVar,
)

T = TypeVar("T")
M = TypeVar("M", bound=Model)
BytesLike = bytes | bytearray | memoryview | str

class AliasPath:
    path: tuple[str | int, ...]
    def __init__(self, first: str | int, *rest: str | int) -> None: ...

class AliasChoices:
    choices: tuple[str | AliasPath, ...]
    def __init__(self, first: str | AliasPath, *rest: str | AliasPath) -> None: ...

class ConfigDict(TypedDict, total=False):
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
    default: Any
    default_factory: Callable[[], Any] | None
    alias: str | None
    validation_alias: str | AliasPath | AliasChoices | None
    serialization_alias: str | None
    title: str | None
    description: str | None
    exclude: bool
    frozen: bool | None
    repr: bool
    strict: bool | None
    gt: float | None
    ge: float | None
    lt: float | None
    le: float | None
    multiple_of: float | None
    min_length: int | None
    max_length: int | None
    pattern: str | None
    format: str | None
    strip_whitespace: bool | None
    max_digits: int | None
    decimal_places: int | None
    allow_inf_nan: bool | None
    discriminator: str | None
    def is_required(self) -> bool: ...

def Field(
    default: Any = ...,
    *,
    default_factory: Callable[[], Any] | None = None,
    alias: str | None = None,
    validation_alias: str | AliasPath | AliasChoices | None = None,
    serialization_alias: str | None = None,
    title: str | None = None,
    description: str | None = None,
    exclude: bool = False,
    frozen: bool | None = None,
    repr: bool = True,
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
) -> Any: ...

def field_validator(
    *fields: str,
    mode: Literal["before", "after", "wrap", "plain"] = "after",
) -> Callable[[Callable[..., Any]], Callable[..., Any]]: ...

def model_validator(
    *,
    mode: Literal["before", "after", "wrap", "plain"] = "after",
) -> Callable[[Callable[..., Any]], Callable[..., Any]]: ...

def field_serializer(
    *fields: str,
    mode: Literal["plain", "wrap"] = "plain",
    when_used: Literal["always", "json", "unless-none", "json-unless-none"] = "always",
) -> Callable[[Callable[..., Any]], Callable[..., Any]]: ...

def model_serializer(
    *,
    mode: Literal["plain", "wrap"] = "plain",
    when_used: Literal["always", "json", "unless-none", "json-unless-none"] = "always",
) -> Callable[[Callable[..., Any]], Callable[..., Any]]: ...

def computed_field(
    func: Callable[..., Any] | None = None,
    *,
    alias: str | None = None,
    repr: bool = True,
) -> Any: ...

class Model:
    model_config: ClassVar[ConfigDict]
    def __init__(self, **data: Any) -> None: ...
    @classmethod
    def model_validate(cls: type[M], obj: Any, *, strict: bool | None = None) -> M: ...
    @classmethod
    def model_validate_json(cls: type[M], data: BytesLike) -> M: ...
    @classmethod
    def model_validate_bytes(
        cls: type[M],
        data: BytesLike,
        format: str | None = None,
        *,
        options: dict[str, Any] | None = None,
    ) -> M: ...
    @classmethod
    def model_validate_many(
        cls: type[M],
        source: Any,
        format: str | None = None,
        *,
        options: dict[str, Any] | None = None,
    ) -> list[M]: ...
    @classmethod
    def iter_validate(
        cls: type[M],
        source: Any,
        format: str | None = None,
        *,
        options: dict[str, Any] | None = None,
    ) -> Iterator[M]: ...
    @classmethod
    def model_rebuild(cls, *, _types_namespace: dict[str, Any] | None = None) -> None: ...
    @classmethod
    def model_json_schema(cls) -> dict[str, Any]: ...
    @classmethod
    def model_fields(cls) -> dict[str, FieldInfo]: ...
    @classmethod
    def model_computed_fields(cls) -> tuple[str, ...]: ...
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
    ) -> dict[str, Any]: ...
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
    ) -> str: ...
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
    ) -> bytes: ...
    def model_copy(self: M, *, update: dict[str, Any] | None = None, deep: bool = False) -> M: ...
    @property
    def model_fields_set(self) -> set[str]: ...
    @property
    def model_extra(self) -> dict[str, Any] | None: ...
    def __eq__(self, other: object) -> bool: ...
    def __hash__(self) -> int: ...
    def __repr__(self) -> str: ...

class TypeAdapter(Generic[T]):
    def __init__(self, tp: Any) -> None: ...
    def validate_python(self, obj: Any, *, strict: bool | None = None) -> T: ...
    def validate_json(self, data: BytesLike) -> T: ...
    def validate_bytes(
        self,
        data: BytesLike,
        format: str | None = None,
        *,
        options: dict[str, Any] | None = None,
    ) -> T: ...
    def dump_python(self, obj: T) -> Any: ...
    def dump_json(self, obj: T) -> str: ...
    def dump_bytes(self, obj: T, format: str = "json") -> bytes: ...
    def json_schema(self) -> dict[str, Any]: ...
