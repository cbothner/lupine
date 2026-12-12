"""Beancount entry printer matching beancount.parser.printer."""
from __future__ import annotations

import datetime
import io
from decimal import Decimal
from typing import Any

from beancount.core import amount as amount_mod
from beancount.core import data
from beancount.core.number import MISSING
from beancount.core.position import Cost, CostSpec, cost_to_str

_INTERNAL_META_KEYS = frozenset({
    "filename",
    "lineno",
    "__duplicate__",
    "__automatic__",
    "__tolerances__",
    "__residual__",
})


def _quote(text: str) -> str:
    single = text.replace("\r\n", " ").replace("\n", " ")
    return '"' + single.replace("\\", "\\\\").replace('"', '\\"') + '"'


def _format_meta_value(value: Any) -> str:
    if isinstance(value, bool):
        return "TRUE" if value else "FALSE"
    if isinstance(value, datetime.date):
        return value.isoformat()
    if isinstance(value, Decimal):
        return format(value, "f")
    if isinstance(value, (int, float)):
        return str(value)
    if isinstance(value, amount_mod.Amount):
        return str(value)
    return _quote(str(value))


def _visible_meta(meta: dict[str, Any] | None) -> list[tuple[str, Any]]:
    if not meta:
        return []
    result = []
    for k, v in meta.items():
        if k in _INTERNAL_META_KEYS or k.startswith("__"):
            continue
        if v is None:
            continue
        result.append((k, v))
    return result


def format_posting_annotation(posting: data.Posting) -> str:
    parts: list[str] = []
    if posting.cost is not None:
        if isinstance(posting.cost, CostSpec):
            has_per = posting.cost.number_per is not None and posting.cost.number_per is not MISSING
            has_total = posting.cost.number_total is not None and posting.cost.number_total is not MISSING
            if not has_per and has_total and not posting.cost.date and not posting.cost.label and not posting.cost.merge:
                cur = f" {posting.cost.currency}" if posting.cost.currency else ""
                parts.append(f"{{{{{format(posting.cost.number_total, 'f')}{cur}}}}}")
            else:
                parts.append(f"{{{cost_to_str(posting.cost)}}}")
        elif isinstance(posting.cost, Cost):
            parts.append(f"{{{cost_to_str(posting.cost)}}}")
    if posting.price is not None:
        parts.append(f"@ {posting.price}")
    return " ".join(parts)


def format_entry(entry: data.Directive, dcontext=None, render_weights: bool = False, prefix: str = "") -> str:
    lines: list[str] = []
    d = entry.date.isoformat()

    if isinstance(entry, data.Transaction):
        flag = entry.flag or "*"
        header_parts = [d, flag]
        if entry.payee is not None and entry.payee != "":
            header_parts.append(_quote(entry.payee))
            header_parts.append(_quote(entry.narration or ""))
        elif entry.narration is not None:
            header_parts.append(_quote(entry.narration))
        else:
            header_parts.append('""')
        for tag in sorted(entry.tags or ()):
            header_parts.append(f"#{tag}" if not tag.startswith("#") else tag)
        for link in sorted(entry.links or ()):
            header_parts.append(f"^{link}" if not link.startswith("^") else link)
        lines.append(prefix + " ".join(header_parts))

        for k, v in _visible_meta(entry.meta):
            lines.append(f"{prefix}  {k}: {_format_meta_value(v)}")

        for p in entry.postings:
            p_flag = f"{p.flag} " if p.flag else ""
            unit_str = ""
            if p.units is not None and p.units is not MISSING:
                unit_str = str(p.units)
            ann = format_posting_annotation(p)
            rhs = " ".join(part for part in (unit_str, ann) if part)
            if rhs:
                lines.append(f"{prefix}  {p_flag}{p.account}  {rhs}")
            else:
                lines.append(f"{prefix}  {p_flag}{p.account}")
            for k, v in _visible_meta(p.meta):
                lines.append(f"{prefix}    {k}: {_format_meta_value(v)}")

    elif isinstance(entry, data.Balance):
        tol = f" ~ {format(entry.tolerance, 'f')} {entry.amount.currency}" if entry.tolerance is not None else ""
        lines.append(f"{prefix}{d} balance {entry.account}  {entry.amount}{tol}")
        for k, v in _visible_meta(entry.meta):
            lines.append(f"{prefix}  {k}: {_format_meta_value(v)}")

    elif isinstance(entry, data.Note):
        tail = [f"#{t}" for t in sorted(entry.tags or ())] + [f"^{l}" for l in sorted(entry.links or ())]
        suffix = (" " + " ".join(tail)) if tail else ""
        lines.append(f"{prefix}{d} note {entry.account} {_quote(entry.comment)}{suffix}")
        for k, v in _visible_meta(entry.meta):
            lines.append(f"{prefix}  {k}: {_format_meta_value(v)}")

    elif isinstance(entry, data.Price):
        lines.append(f"{prefix}{d} price {entry.currency}  {entry.amount}")

    elif isinstance(entry, data.Open):
        curs = (" " + ",".join(entry.currencies)) if entry.currencies else ""
        booking = f' "{entry.booking.value}"' if hasattr(entry.booking, "value") else (f' "{entry.booking}"' if entry.booking else "")
        lines.append(f"{prefix}{d} open {entry.account}{curs}{booking}")

    elif isinstance(entry, data.Close):
        lines.append(f"{prefix}{d} close {entry.account}")

    elif isinstance(entry, data.Pad):
        lines.append(f"{prefix}{d} pad {entry.account} {entry.source_account}")

    elif isinstance(entry, data.Document):
        lines.append(f"{prefix}{d} document {entry.account} {_quote(entry.filename)}")

    elif isinstance(entry, data.Event):
        lines.append(f"{prefix}{d} event {_quote(entry.type)} {_quote(entry.description)}")

    elif isinstance(entry, data.Custom):
        vals = " ".join(_format_meta_value(v) for v in entry.values)
        lines.append(f"{prefix}{d} custom {_quote(entry.type)} {vals}".rstrip())

    else:
        lines.append(f"{prefix}; Unsupported directive: {entry!r}")

    return "\n".join(lines) + "\n"


def print_entry(entry: data.Directive, dcontext=None, render_weights: bool = False, file=None, prefix: str = "") -> None:
    text = format_entry(entry, dcontext=dcontext, render_weights=render_weights, prefix=prefix)
    if file is None:
        print(text)
    else:
        file.write(text)


def print_entries(entries: data.Entries, dcontext=None, render_weights: bool = False, file=None, prefix: str = "") -> None:
    buf = io.StringIO() if file is None else file
    for entry in entries:
        buf.write(format_entry(entry, dcontext=dcontext, render_weights=render_weights, prefix=prefix))
        buf.write("\n")
    if file is None:
        print(buf.getvalue())
