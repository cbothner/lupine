"""Date parsing helpers matching beangulp.date_utils."""
from __future__ import annotations

import datetime
import re

_FORMATS = (
    "%Y-%m-%d",
    "%Y/%m/%d",
    "%m/%d/%Y",
    "%d/%m/%Y",
    "%m-%d-%Y",
    "%d-%m-%Y",
    "%Y-%m-%d %H:%M:%S",
    "%Y/%m/%d %H:%M:%S",
    "%b %d, %Y",
    "%B %d, %Y",
    "%d %b %Y",
    "%d %B %Y",
    "%d-%b-%Y",
    "%d-%B-%Y",
)


def parse_date_liberally(string: str, parse_kwargs=None) -> datetime.date:
    text = (string or "").strip()
    if not text:
        raise ValueError("Empty date string")
    dayfirst = bool((parse_kwargs or {}).get("dayfirst", False))
    fmts = list(_FORMATS)
    if dayfirst:
        fmts.remove("%d/%m/%Y")
        fmts.insert(2, "%d/%m/%Y")
    for fmt in fmts:
        try:
            return datetime.datetime.strptime(text, fmt).date()
        except ValueError:
            pass
    # Strip trailing time component if present
    head = re.split(r"[T\s]+", text, maxsplit=1)[0]
    if head != text:
        for fmt in fmts:
            try:
                return datetime.datetime.strptime(head, fmt).date()
            except ValueError:
                pass
    raise ValueError(f"Unable to parse date: {string!r}")
