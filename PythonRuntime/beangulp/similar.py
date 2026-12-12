"""Similarity comparison for duplicate detection matching beangulp.similar."""
from __future__ import annotations

import collections
import datetime
import re
from decimal import Decimal
from functools import lru_cache
from typing import Callable, Optional

from beancount.core import amount, data, interpolate
from beancount.core.number import ONE, ZERO

Comparator = Callable[[data.Directive, data.Directive], bool]


class _HashableRef:
    def __init__(self, obj):
        self.obj = obj

    def __hash__(self) -> int:
        return id(self.obj)

    def __eq__(self, other: object) -> bool:
        return isinstance(other, _HashableRef) and other.obj is self.obj

    def __getattr__(self, name: str):
        return getattr(self.obj, name)


def amounts_map(entry: data.Transaction) -> dict[tuple[str, str], Decimal]:
    totals: dict[tuple[str, str], Decimal] = collections.defaultdict(Decimal)
    for posting in entry.postings:
        if posting.meta and interpolate.AUTOMATIC_META in posting.meta:
            continue
        if isinstance(posting.units, amount.Amount) and isinstance(posting.units.currency, str) and posting.units.number is not None:
            totals[(posting.account, posting.units.currency)] += posting.units.number
    return totals


amounts_map_cached = lru_cache(maxsize=4096)(amounts_map)


def heuristic_comparator(
    max_date_delta: Optional[datetime.timedelta] = None,
    epsilon: Optional[Decimal] = None,
) -> Comparator:
    if epsilon is None:
        epsilon = Decimal("0.05")

    def cmp(entry1: data.Directive, entry2: data.Directive) -> bool:
        if not isinstance(entry1, data.Transaction) or not isinstance(entry2, data.Transaction):
            return False

        if max_date_delta is not None:
            delta = (entry1.date - entry2.date) if entry1.date > entry2.date else (entry2.date - entry1.date)
            if delta > max_date_delta:
                return False

        amounts1 = amounts_map_cached(_HashableRef(entry1))
        amounts2 = amounts_map_cached(_HashableRef(entry2))

        common_keys = set(amounts1) & set(amounts2)
        for key in sorted(common_keys):
            num1 = amounts1[key]
            num2 = amounts2[key]
            if num1 == ZERO and num2 == ZERO:
                break
            if num1 == ZERO or num2 == ZERO:
                continue
            if (num1 > ZERO) != (num2 > ZERO):
                continue
            ratio = abs(num1 / num2)
            if ratio == ZERO:
                return False
            if ratio < ONE:
                ratio = ONE / ratio
            if (ratio - ONE) < epsilon:
                break
        else:
            return False

        accounts1 = {p.account for p in entry1.postings}
        accounts2 = {p.account for p in entry2.postings}
        return accounts1.issubset(accounts2) or accounts2.issubset(accounts1)

    return cmp


comparator = heuristic_comparator


def same_link_comparator(regex: Optional[str] = None) -> Comparator:
    def cmp(entry1: data.Directive, entry2: data.Directive) -> bool:
        if not isinstance(entry1, data.Transaction) or not isinstance(entry2, data.Transaction):
            return False
        links1 = entry1.links or data.EMPTY_SET
        links2 = entry2.links or data.EMPTY_SET
        if regex:
            links1 = {link for link in links1 if re.match(regex, link)}
            links2 = {link for link in links2 if re.match(regex, link)}
        return bool(links1 & links2)

    return cmp


def find_similar_entries(entries, existing_entries, cmp=None, window_days: int = 2):
    window_head = datetime.timedelta(days=window_days)
    window_tail = datetime.timedelta(days=window_days + 1)
    if cmp is None:
        cmp = heuristic_comparator()
    duplicates = []
    if existing_entries is not None:
        ordered = sorted(existing_entries, key=lambda e: e.date)
        for entry in data.filter_txns(entries):
            for target in data.filter_txns(
                data.iter_entry_dates(ordered, entry.date - window_head, entry.date + window_tail)
            ):
                if cmp(entry, target):
                    duplicates.append((entry, target))
                    break
    return duplicates
