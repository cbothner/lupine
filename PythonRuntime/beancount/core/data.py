"""Directive and posting data structures matching beancount.core.data."""
from __future__ import annotations

import bisect
import datetime
import enum
from decimal import Decimal
from typing import Any, Iterator, NamedTuple, Optional, Union

from beancount.core.amount import Amount
from beancount.core.flags import FLAG_OKAY
from beancount.core.number import D, MISSING
from beancount.core.position import Cost, CostSpec

Account = str
Currency = str
Flag = str
Meta = dict[str, Any]

EMPTY_SET: frozenset[str] = frozenset()


class Booking(enum.Enum):
    STRICT = "STRICT"
    STRICT_WITH_SIZE = "STRICT_WITH_SIZE"
    NONE = "NONE"
    AVERAGE = "AVERAGE"
    AVERAGE_ONLY = "AVERAGE_ONLY"
    FIFO = "FIFO"
    LIFO = "LIFO"
    HIFO = "HIFO"


class Posting(NamedTuple):
    account: Account
    units: Optional[Amount]
    cost: Optional[Union[Cost, CostSpec]]
    price: Optional[Amount]
    flag: Optional[Flag]
    meta: Optional[Meta]


class Open(NamedTuple):
    meta: Meta
    date: datetime.date
    account: Account
    currencies: Optional[list[Currency]]
    booking: Optional[Booking]


class Close(NamedTuple):
    meta: Meta
    date: datetime.date
    account: Account


class Commodity(NamedTuple):
    meta: Meta
    date: datetime.date
    currency: Currency


class Pad(NamedTuple):
    meta: Meta
    date: datetime.date
    account: Account
    source_account: Account


class Balance(NamedTuple):
    meta: Meta
    date: datetime.date
    account: Account
    amount: Amount
    tolerance: Optional[Decimal]
    diff_amount: Optional[Amount]


class Transaction(NamedTuple):
    meta: Meta
    date: datetime.date
    flag: Flag
    payee: Optional[str]
    narration: Optional[str]
    tags: frozenset[str]
    links: frozenset[str]
    postings: list[Posting]


class Note(NamedTuple):
    meta: Meta
    date: datetime.date
    account: Account
    comment: str
    tags: frozenset[str] = EMPTY_SET
    links: frozenset[str] = EMPTY_SET


class Event(NamedTuple):
    meta: Meta
    date: datetime.date
    type: str
    description: str


class Query(NamedTuple):
    meta: Meta
    date: datetime.date
    name: str
    query_string: str


class Price(NamedTuple):
    meta: Meta
    date: datetime.date
    currency: Currency
    amount: Amount


class Document(NamedTuple):
    meta: Meta
    date: datetime.date
    account: Account
    filename: str
    tags: frozenset[str] = EMPTY_SET
    links: frozenset[str] = EMPTY_SET


class Custom(NamedTuple):
    meta: Meta
    date: datetime.date
    type: str
    values: list[Any]


ALL_DIRECTIVES = (
    Open,
    Close,
    Commodity,
    Pad,
    Balance,
    Transaction,
    Note,
    Event,
    Query,
    Price,
    Document,
    Custom,
)

Directive = Union[
    Open,
    Close,
    Commodity,
    Pad,
    Balance,
    Transaction,
    Note,
    Event,
    Query,
    Price,
    Document,
    Custom,
]

Entries = list[Directive]

SORT_ORDER = {
    Open: -2,
    Balance: -1,
    Document: 1,
    Close: 2,
}


def new_metadata(filename: str, lineno: int, kvlist: Optional[dict[str, Any]] = None) -> Meta:
    meta: Meta = {"filename": filename, "lineno": lineno}
    if kvlist:
        meta.update(kvlist)
    return meta


def entry_sortkey(entry: Directive) -> tuple[datetime.date, int, int]:
    meta = getattr(entry, "meta", None) or {}
    lineno = meta.get("lineno", 0)
    if not isinstance(lineno, int):
        lineno = 0
    return (entry.date, SORT_ORDER.get(type(entry), 0), lineno)


def sorted(entries: Entries) -> Entries:
    return __builtins__["sorted"](entries, key=entry_sortkey) if isinstance(__builtins__, dict) else __import__("builtins").sorted(entries, key=entry_sortkey)


def filter_txns(entries: Entries) -> Iterator[Transaction]:
    for entry in entries:
        if isinstance(entry, Transaction):
            yield entry


def iter_entry_dates(
    entries: Entries,
    date_begin: datetime.date,
    date_end: datetime.date,
) -> Iterator[Directive]:
    dates = [entry.date for entry in entries]
    lo = bisect.bisect_left(dates, date_begin)
    hi = bisect.bisect_left(dates, date_end)
    for idx in range(lo, hi):
        yield entries[idx]


def create_simple_posting(entry: Transaction, account: Account, number: Any, currency: Optional[Currency]) -> Posting:
    units = None if number is None or currency is None else Amount(D(number), currency)
    posting = Posting(account, units, None, None, None, None)
    entry.postings.append(posting)
    return posting


def create_simple_posting_with_cost(
    entry: Transaction,
    account: Account,
    number: Any,
    currency: Currency,
    cost_number: Any,
    cost_currency: Currency,
) -> Posting:
    units = Amount(D(number), currency)
    cost = Cost(D(cost_number), cost_currency, None, None)
    posting = Posting(account, units, cost, None, None, None)
    entry.postings.append(posting)
    return posting


def create_simple_posting_with_price(
    entry: Transaction,
    account: Account,
    number: Any,
    currency: Currency,
    price_number: Any,
    price_currency: Currency,
) -> Posting:
    units = Amount(D(number), currency)
    price = Amount(D(price_number), price_currency)
    posting = Posting(account, units, None, price, None, None)
    entry.postings.append(posting)
    return posting


def sanity_check_types(entry: Directive, allow_none_for_tags_and_links: bool = False) -> None:
    assert isinstance(entry, ALL_DIRECTIVES), f"Invalid directive type: {type(entry)!r}"
    assert isinstance(entry.meta, dict), f"Invalid meta type: {type(entry.meta)!r}"
    assert isinstance(entry.date, datetime.date), f"Invalid date type: {type(entry.date)!r}"
    if isinstance(entry, Transaction):
        assert entry.flag is None or isinstance(entry.flag, str)
        assert entry.payee is None or isinstance(entry.payee, str)
        assert entry.narration is None or isinstance(entry.narration, str)
        if not allow_none_for_tags_and_links:
            assert isinstance(entry.tags, (set, frozenset))
            assert isinstance(entry.links, (set, frozenset))
        assert isinstance(entry.postings, list)
        for posting in entry.postings:
            assert isinstance(posting, Posting)
            assert isinstance(posting.account, str)
            assert posting.units is None or posting.units is MISSING or isinstance(posting.units, Amount)
            if isinstance(posting.units, Amount):
                assert posting.units.number is None or posting.units.number is MISSING or isinstance(posting.units.number, Decimal)
                assert posting.units.currency is None or posting.units.currency is MISSING or isinstance(posting.units.currency, str)
            assert posting.cost is None or isinstance(posting.cost, (Cost, CostSpec))
            assert posting.price is None or isinstance(posting.price, Amount)
            assert posting.meta is None or isinstance(posting.meta, dict)
