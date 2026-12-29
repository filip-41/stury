"""Python-side structured validation exception subclassing `SturySchemaError`."""

from __future__ import annotations

import json as _json
from typing import Any

from stury._stury import SturySchemaError


class SturyValidationError(SturySchemaError):
    """Schema or model validation error carrying structured per-location error details."""

    def __init__(
        self,
        message: str = "validation failed",
        errors: list[dict[str, Any]] | None = None,
        total_count: int | None = None,
    ) -> None:
        super().__init__(message)
        self._errors: list[dict[str, Any]] = list(errors) if errors else []
        self._total_count: int = total_count if total_count is not None else len(self._errors)

    def errors(self) -> list[dict[str, Any]]:
        """Return a shallow copy of structured validation error dicts."""
        return [dict(e) for e in self._errors]

    def error_count(self) -> int:
        """Return the total number of validation errors."""
        return self._total_count

    def json(self) -> str:
        """Serialize structured validation errors as a JSON string."""
        return _json.dumps(self._errors)

    def __reduce__(
        self,
    ) -> tuple[type[SturyValidationError], tuple[str, list[dict[str, Any]]] | tuple[str, list[dict[str, Any]], int]]:
        msg = self.args[0] if self.args else "validation failed"
        if self._total_count != len(self._errors):
            return (type(self), (msg, self._errors, self._total_count))
        return (type(self), (msg, self._errors))


SturyValidationError.__module__ = "stury"
