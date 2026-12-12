"""Identification helpers matching beangulp.identify."""
from __future__ import annotations

FILE_TOO_LARGE_THRESHOLD = 8 * 1024 * 1024


def identify(importers, filepath: str):
    for importer in importers:
        if importer.identify(filepath):
            return importer
    return None
