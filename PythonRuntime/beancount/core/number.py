"""Decimal number helpers matching beancount.core.number."""
from __future__ import annotations

import re
from decimal import Decimal

ZERO = Decimal(0)
HALF = Decimal("0.5")
ONE = Decimal(1)


class _MissingType:
    def __repr__(self) -> str:
        return "<MISSING>"


MISSING = _MissingType()
NUMBER_RE = r"[+-]?\s*[0-9,]+(?:\.[0-9]*)?"
_CLEAN_RE = re.compile(r"[,\s]+")


def D(strord: str | Decimal | int | float | None = None) -> Decimal:
    if strord is None or strord == "":
        return Decimal()
    if isinstance(strord, Decimal):
        return strord
    if isinstance(strord, int):
        return Decimal(strord)
    if isinstance(strord, float):
        return Decimal(str(strord))
    if isinstance(strord, str):
        cleaned = _CLEAN_RE.sub("", strord)
        return Decimal(cleaned) if cleaned else Decimal()
    raise TypeError(f"Unsupported type for D(): {type(strord)!r}")


def round_to(number: Decimal, increment: Decimal) -> Decimal:
    return int((number / increment).to_integral_value()) * increment


def same_sign(number1: Decimal, number2: Decimal) -> bool:
    return (number1 >= 0) == (number2 >= 0)
