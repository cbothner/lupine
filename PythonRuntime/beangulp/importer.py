"""Importer base class and legacy protocol adapter matching beangulp.importer."""
from __future__ import annotations

import abc
import datetime
import inspect
from typing import Optional

from beancount.core import data, flags
from beangulp import cache, extract, similar, utils


class Importer(abc.ABC):
    @property
    def name(self) -> str:
        return f"{self.__class__.__module__}.{self.__class__.__name__}"

    @abc.abstractmethod
    def identify(self, filepath: str) -> bool:
        raise NotImplementedError

    @abc.abstractmethod
    def account(self, filepath: str) -> data.Account:
        raise NotImplementedError

    def date(self, filepath: str) -> Optional[datetime.date]:
        return None

    def filename(self, filepath: str) -> Optional[str]:
        return None

    def extract(self, filepath: str, existing: data.Entries) -> data.Entries:
        return []

    cmp = staticmethod(similar.heuristic_comparator())

    def deduplicate(self, entries: data.Entries, existing: data.Entries) -> None:
        window = datetime.timedelta(days=2)
        extract.mark_duplicate_entries(entries, existing, window, self.cmp)

    def sort(self, entries: data.Entries, reverse: bool = False) -> None:
        entries.sort(key=data.entry_sortkey, reverse=reverse)


class ImporterProtocol:
    FLAG = flags.FLAG_OKAY

    def name(self) -> str:
        return f"{self.__class__.__module__}.{self.__class__.__name__}"

    __str__ = name

    def identify(self, file) -> bool:
        return False

    def file_account(self, file) -> data.Account:
        raise NotImplementedError

    def file_date(self, file) -> Optional[datetime.date]:
        return None

    def file_name(self, file) -> Optional[str]:
        return None

    def extract(self, file, existing_entries: Optional[data.Entries] = None) -> data.Entries:
        return []


class Adapter(Importer):
    def __init__(self, importer: ImporterProtocol):
        self.importer = importer

    @property
    def name(self) -> str:
        return self.importer.name()

    def identify(self, filepath: str) -> bool:
        return bool(self.importer.identify(cache.get_file(filepath)))

    def account(self, filepath: str) -> data.Account:
        return self.importer.file_account(cache.get_file(filepath))

    def date(self, filepath: str) -> Optional[datetime.date]:
        return self.importer.file_date(cache.get_file(filepath))

    def filename(self, filepath: str) -> Optional[str]:
        name = self.importer.file_name(cache.get_file(filepath))
        return utils.idify(name) if name else None

    def extract(self, filepath: str, existing: data.Entries) -> data.Entries:
        params = inspect.signature(self.importer.extract).parameters
        if len(params) > 1:
            return self.importer.extract(cache.get_file(filepath), existing)
        return self.importer.extract(cache.get_file(filepath))
