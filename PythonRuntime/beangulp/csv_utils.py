"""CSV helpers matching beangulp.csv_utils."""
from __future__ import annotations

import csv


def csv_clean_header(header):
    return [cell.strip() for cell in header]


def read_csv(filepath: str, encoding: str = "utf-8-sig", **kwargs):
    with open(filepath, newline="", encoding=encoding) as fp:
        return list(csv.reader(fp, **kwargs))
