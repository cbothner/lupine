"""pdfplumber compatibility shim backed by native Swift PDFKit extraction."""
from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any


def _call_native_pdf(payload: dict[str, Any]) -> dict[str, Any]:
    try:
        import _ledger_native  # type: ignore

        raw = _ledger_native.pdf_extract(json.dumps(payload))
        return json.loads(raw)
    except ImportError:
        pass

    cache_path = os.environ.get("LEDGER_PDF_CACHE")
    if cache_path and os.path.isfile(cache_path):
        cache = json.loads(Path(cache_path).read_text(encoding="utf-8"))
        key = str(Path(payload["path"]).resolve())
        entry = cache.get(key) or cache.get(payload["path"])
        if entry is not None:
            mode = payload.get("mode")
            if mode == "pdfplumber_open":
                return {
                    "ok": True,
                    "pages": [
                        {
                            "pageNumber": p["pageNumber"],
                            "width": p["width"],
                            "height": p["height"],
                        }
                        for p in entry.get("pages", [])
                    ],
                }
            if mode == "pdfplumber_page":
                idx = int(payload.get("pageIndex", 0))
                pages = entry.get("pages", [])
                if 0 <= idx < len(pages):
                    return {
                        "ok": True,
                        "text": pages[idx].get("text", ""),
                        "words": pages[idx].get("words", []),
                    }
                return {"ok": False, "error": f"Page index {idx} out of range"}

    raise RuntimeError("Native PDF extractor is unavailable for pdfplumber.open()")


class Page:
    def __init__(self, pdf: PDF, page_number: int, width: float, height: float):
        self.pdf = pdf
        self.page_number = page_number
        self.width = width
        self.height = height
        self._cache: dict[tuple[float, float, bool], dict[str, Any]] = {}

    def _extract(self, x_tolerance: float = 3.0, y_tolerance: float = 3.0, layout: bool = False) -> dict[str, Any]:
        key = (float(x_tolerance), float(y_tolerance), bool(layout))
        if key not in self._cache:
            resp = _call_native_pdf({
                "path": self.pdf.path,
                "mode": "pdfplumber_page",
                "pageIndex": self.page_number - 1,
                "xTolerance": float(x_tolerance),
                "yTolerance": float(y_tolerance),
                "layout": bool(layout),
            })
            if not resp.get("ok"):
                raise RuntimeError(resp.get("error") or "Failed to extract PDF page")
            self._cache[key] = resp
        return self._cache[key]

    def extract_text(
        self,
        x_tolerance: float = 3,
        y_tolerance: float = 3,
        layout: bool = False,
        **kwargs,
    ) -> str:
        return self._extract(x_tolerance=x_tolerance, y_tolerance=y_tolerance, layout=layout).get("text", "")

    def extract_words(self, x_tolerance: float = 3, y_tolerance: float = 3, **kwargs) -> list[dict[str, Any]]:
        return list(self._extract(x_tolerance=x_tolerance, y_tolerance=y_tolerance, layout=False).get("words", []))

    def extract_tables(self, **kwargs) -> list[list[list[str | None]]]:
        return []


class PDF:
    def __init__(self, path: str):
        self.path = str(path)
        self.metadata: dict[str, Any] = {}
        resp = _call_native_pdf({"path": self.path, "mode": "pdfplumber_open"})
        if not resp.get("ok"):
            raise RuntimeError(resp.get("error") or f"Could not open PDF: {self.path}")
        self.pages: list[Page] = [
            Page(
                self,
                page_number=int(p.get("pageNumber", i + 1)),
                width=float(p.get("width", 612.0)),
                height=float(p.get("height", 792.0)),
            )
            for i, p in enumerate(resp.get("pages", []))
        ]

    def close(self) -> None:
        pass

    def __enter__(self) -> PDF:
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.close()


def open(path_or_fp, **kwargs) -> PDF:
    if isinstance(path_or_fp, (str, os.PathLike)):
        return PDF(os.fspath(path_or_fp))
    if hasattr(path_or_fp, "name"):
        return PDF(str(path_or_fp.name))
    raise TypeError(f"Unsupported PDF input for pdfplumber.open(): {type(path_or_fp)!r}")
