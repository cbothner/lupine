"""Lightweight pure-Python beangulp compatibility layer for Lupine iOS."""
from __future__ import annotations

import warnings

from beangulp import cache
from beangulp import csv_utils
from beangulp import date_utils
from beangulp import exceptions
from beangulp import extract
from beangulp import identify
from beangulp import similar
from beangulp import utils
from beangulp.importer import Adapter, Importer, ImporterProtocol


def _wrap_importer(importer):
    if isinstance(importer, Importer):
        return importer
    if isinstance(importer, ImporterProtocol):
        return Adapter(importer)
    raise TypeError(f"Expected beangulp.Importer, got {type(importer)!r}")


class Ingest:
    """Lightweight Ingest holder matching beangulp.Ingest signature."""

    def __init__(self, importers, hooks=None):
        self.importers = [_wrap_importer(i) for i in importers]
        self.hooks = list(hooks) if hooks is not None else []
        while extract.find_duplicate_entries in self.hooks:
            self.hooks.remove(extract.find_duplicate_entries)
            warnings.warn(
                "beangulp.extract.find_duplicate_entries is deprecated; deduplication is built into Importer.",
                stacklevel=2,
            )

    def __call__(self):
        return None


__all__ = [
    "Adapter",
    "Importer",
    "ImporterProtocol",
    "Ingest",
    "cache",
    "csv_utils",
    "date_utils",
    "exceptions",
    "extract",
    "identify",
    "similar",
    "utils",
]
