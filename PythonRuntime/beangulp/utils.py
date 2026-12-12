"""Small utility helpers matching beangulp.utils."""
from __future__ import annotations

import os
import re


def idify(string: str) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9._-]+", "_", string.strip())
    return cleaned.strip("_")


def is_mimetype(filepath: str, expected) -> bool:
    import mimetypes

    guessed, _ = mimetypes.guess_type(filepath)
    if isinstance(expected, str):
        expected = {expected}
    return guessed in expected


def walk(file_or_dirs):
    for item in file_or_dirs:
        if os.path.isdir(item):
            for root, _dirs, files in os.walk(item):
                for name in sorted(files):
                    yield os.path.join(root, name)
        else:
            yield item
