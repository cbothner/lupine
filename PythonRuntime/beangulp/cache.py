"""File memoization helper for legacy ImporterProtocol importers."""
from __future__ import annotations

import mimetypes
from pathlib import Path


class _FileMemo:
    def __init__(self, filename: str):
        self.name = str(filename)
        self._cache: dict[object, object] = {}

    def convert(self, converter_func):
        if converter_func not in self._cache:
            self._cache[converter_func] = converter_func(self.name)
        return self._cache[converter_func]

    def contents(self) -> str:
        return self.convert(lambda fn: Path(fn).read_text(encoding="utf-8", errors="replace"))

    def head(self, num_bytes: int = 8192, encoding: str = "utf-8") -> str:
        key = ("head", num_bytes, encoding)
        if key not in self._cache:
            raw = Path(self.name).read_bytes()[:num_bytes]
            self._cache[key] = raw.decode(encoding, errors="replace")
        return self._cache[key]

    def mimetype(self) -> str:
        guessed, _ = mimetypes.guess_type(self.name)
        return guessed or "application/octet-stream"


def get_file(filename: str) -> _FileMemo:
    return _FileMemo(filename)
