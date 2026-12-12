"""Cost, CostSpec, and Position matching beancount.core.position."""
from __future__ import annotations

import datetime
from decimal import Decimal
from typing import NamedTuple, Optional

from beancount.core.amount import Amount
from beancount.core.number import MISSING


class Cost(NamedTuple):
    number: Decimal
    currency: str
    date: Optional[datetime.date] = None
    label: Optional[str] = None


class CostSpec(NamedTuple):
    number_per: Optional[Decimal]
    number_total: Optional[Decimal]
    currency: Optional[str]
    date: Optional[datetime.date]
    label: Optional[str]
    merge: Optional[bool]


class Position(NamedTuple):
    units: Amount
    cost: Optional[Cost | CostSpec] = None

    def __str__(self) -> str:
        return to_string(self)


def _fmt_dec(val: Decimal) -> str:
    return format(val, "f")


def cost_to_str(cost: Cost | CostSpec | None, dformat=None, detail: bool = True) -> str:
    if cost is None:
        return ""
    parts: list[str] = []
    if isinstance(cost, Cost):
        if cost.number is not None and cost.number is not MISSING and cost.currency:
            parts.append(f"{_fmt_dec(cost.number)} {cost.currency}")
        if detail and cost.date is not None:
            parts.append(cost.date.isoformat())
        if detail and cost.label:
            escaped = cost.label.replace("\\", "\\\\").replace('"', '\\"')
            parts.append(f'"{escaped}"')
        return ", ".join(parts)

    # CostSpec
    has_per = cost.number_per is not None and cost.number_per is not MISSING
    has_total = cost.number_total is not None and cost.number_total is not MISSING
    if has_per or has_total:
        cur = f" {cost.currency}" if cost.currency and cost.currency is not MISSING else ""
        if has_per and has_total:
            parts.append(f"{_fmt_dec(cost.number_per)} # {_fmt_dec(cost.number_total)}{cur}")
        elif has_per:
            parts.append(f"{_fmt_dec(cost.number_per)}{cur}")
        elif has_total:
            parts.append(f"# {_fmt_dec(cost.number_total)}{cur}")
    elif cost.currency and cost.currency is not MISSING:
        parts.append(cost.currency)

    if detail and cost.date is not None:
        parts.append(cost.date.isoformat())
    if detail and cost.label:
        escaped = cost.label.replace("\\", "\\\\").replace('"', '\\"')
        parts.append(f'"{escaped}"')
    if cost.merge:
        parts.append("*")
    return ", ".join(parts)


def to_string(pos: Position, dformat=None, detail: bool = True) -> str:
    s = str(pos.units)
    if pos.cost is not None:
        cost_str = cost_to_str(pos.cost, dformat=dformat, detail=detail)
        s = f"{s} {{{cost_str}}}"
    return s
