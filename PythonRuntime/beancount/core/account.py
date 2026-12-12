"""Account name helpers matching beancount.core.account."""
from __future__ import annotations

import unicodedata

sep = ":"


def _is_valid_component(part: str, *, first: bool) -> bool:
    if not part:
        return False
    head = part[0]
    cat = unicodedata.category(head)
    if first:
        if cat != "Lu":
            return False
    else:
        if cat not in ("Lu", "Nd"):
            return False
    for ch in part[1:]:
        if ch == "-":
            continue
        c = unicodedata.category(ch)
        if not (c.startswith("L") or c.startswith("N")):
            return False
    return True


def is_valid(name: str) -> bool:
    if not isinstance(name, str) or sep not in name:
        return False
    parts = name.split(sep)
    return _is_valid_component(parts[0], first=True) and all(
        _is_valid_component(p, first=False) for p in parts[1:]
    )


def join(*components: str) -> str:
    return sep.join(c for c in components if c)


def split(account_name: str) -> list[str]:
    return account_name.split(sep) if account_name else []


def root(num_components: int, account_name: str) -> str:
    return sep.join(account_name.split(sep)[:num_components])


def parent(account_name: str) -> str:
    if sep not in account_name:
        return ""
    return account_name.rsplit(sep, 1)[0]


def leaf(account_name: str) -> str:
    return account_name.rsplit(sep, 1)[-1]


def has_component(account_name: str, component: str) -> bool:
    return component in account_name.split(sep)
