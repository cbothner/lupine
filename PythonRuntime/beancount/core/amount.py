"""Amount representation matching beancount.core.amount."""
from __future__ import annotations

import re
from decimal import Decimal
from typing import NamedTuple, Optional

from beancount.core.number import D, MISSING, NUMBER_RE

CURRENCY_RE = r"[A-Z][A-Z0-9'._-]{0,22}[A-Z0-9]|[A-Z]"
_AMOUNT_RE = re.compile(rf"^\s*({NUMBER_RE})\s+({CURRENCY_RE})\s*$")


class Amount(NamedTuple):
    number: Optional[Decimal]
    currency: Optional[str]

    def __str__(self) -> str:
        if self.number is None or self.number is MISSING:
            num = ""
        else:
            num = format(self.number, "f")
        cur = self.currency if (self.currency is not None and self.currency is not MISSING) else ""
        if num and cur:
            return f"{num} {cur}"
        return num or cur

    def to_string(self, dformat=None) -> str:
        return str(self)

    def __bool__(self) -> bool:
        return self.number is not None and self.number != 0

    def __neg__(self) -> Amount:
        if self.number is None or self.number is MISSING:
            return self
        return Amount(-self.number, self.currency)

    def __lt__(self, other: object) -> bool:
        if not isinstance(other, Amount):
            return NotImplemented
        return (self.currency or "", self.number or Decimal(0)) < (
            other.currency or "",
            other.number or Decimal(0),
        )

    @staticmethod
    def from_string(string: str) -> Amount:
        match = _AMOUNT_RE.match(string)
        if not match:
            raise ValueError(f"Invalid string for amount: {string!r}")
        return Amount(D(match.group(1)), match.group(2))

    valid = True


A = Amount.from_string


def mul(amount: Amount, number: Decimal) -> Amount:
    assert isinstance(amount.number, Decimal)
    return Amount(amount.number * number, amount.currency)


def div(amount: Amount, number: Decimal) -> Amount:
    assert isinstance(amount.number, Decimal)
    return Amount(amount.number / number, amount.currency)


def add(amount1: Amount, amount2: Amount) -> Amount:
    if amount1.currency != amount2.currency:
        raise ValueError(f"Cannot add amounts with different currencies: {amount1} vs {amount2}")
    assert amount1.number is not None and amount2.number is not None
    return Amount(amount1.number + amount2.number, amount1.currency)


def sub(amount1: Amount, amount2: Amount) -> Amount:
    if amount1.currency != amount2.currency:
        raise ValueError(f"Cannot subtract amounts with different currencies: {amount1} vs {amount2}")
    assert amount1.number is not None and amount2.number is not None
    return Amount(amount1.number - amount2.number, amount1.currency)


def abs(amount: Amount) -> Amount:
    if amount.number is None:
        return amount
    return amount if amount.number >= 0 else Amount(-amount.number, amount.currency)


def null(currency: str) -> Amount:
    return Amount(Decimal(0), currency)


def sortkey(amount: Amount) -> tuple[str, Decimal]:
    return (amount.currency or "", amount.number or Decimal(0))
