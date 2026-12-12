"""Extraction and duplicate-marking utilities matching beangulp.extract."""
from __future__ import annotations

import bisect
import datetime
import operator
import textwrap
from typing import Callable

from beancount.core import data
from beancount.parser import printer
from beangulp import similar

HEADER = ";; -*- mode: beancount -*-\n"
SECTION = "**** {}"
DUPLICATE = "__duplicate__"


def extract_from_file(importer, filename: str, existing_entries: data.Entries) -> data.Entries:
    entries = importer.extract(filename, existing_entries)
    if not entries:
        return []
    entries = list(entries)
    importer.sort(entries)
    for entry in entries:
        data.sanity_check_types(entry)
    return entries


def sort_extracted_entries(extracted) -> None:
    def key(element):
        filename, entries, account, _importer = element
        dates = [entry.date for entry in entries]
        if dates:
            max_date, min_date = max(dates), min(dates)
        else:
            max_date = min_date = datetime.date(9999, 1, 1)
        return max_date, account, min_date, filename

    extracted.sort(key=key)


def mark_duplicate_entries(
    entries: data.Entries,
    existing: data.Entries,
    window: datetime.timedelta,
    compare: Callable[[data.Directive, data.Directive], bool],
) -> None:
    # Sort a shallow copy so callers' existing list is never mutated.
    ordered = sorted(existing or (), key=operator.attrgetter("date"))
    dates = [entry.date for entry in ordered]

    for entry in entries:
        lo = bisect.bisect_left(dates, entry.date - window)
        hi = bisect.bisect_right(dates, entry.date + window)
        for idx in range(lo, hi):
            target = ordered[idx]
            if compare(entry, target):
                entry.meta[DUPLICATE] = target
                break


def find_duplicate_entries(extracted, existing):
    existing_copy = list(existing or ())
    ret = []
    for filepath, entries, account, importer in extracted:
        existing_copy.sort(key=operator.attrgetter("date"))
        pairs = similar.find_similar_entries(entries, existing_copy)
        duplicates = {id(duplicate): source for duplicate, source in pairs}
        marked = []
        for entry in entries:
            if id(entry) in duplicates:
                meta = dict(entry.meta)
                meta[DUPLICATE] = duplicates[id(entry)]
                entry = entry._replace(meta=meta)
            marked.append(entry)
        ret.append((filepath, marked, account, importer))
        existing_copy.extend(marked)
    return ret


def print_extracted_entries(extracted, output) -> None:
    if extracted and HEADER:
        output.write(HEADER + "\n")
    for filepath, entries, _account, _importer in extracted:
        output.write(SECTION.format(filepath) + "\n\n")
        for entry in entries:
            duplicate = entry.meta.get(DUPLICATE, False)
            text = printer.format_entry(entry)
            if duplicate:
                if isinstance(duplicate, type(entry)):
                    fn = duplicate.meta.get("filename")
                    ln = duplicate.meta.get("lineno")
                    if fn and ln:
                        output.write(f"; duplicate of {fn}:{ln}\n")
                text = textwrap.indent(text, "; ")
            output.write(text)
            output.write("\n")
        output.write("\n")
