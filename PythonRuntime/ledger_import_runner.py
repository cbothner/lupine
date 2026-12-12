"""Ledger iOS/macOS Python importer bridge runner.

Executes a user's Fava/beangulp import_config script directly (via runpy.run_path),
matching Fava's load_import_config / extract_from_file / deduplicate / hooks flow,
and exchanges structured JSON with Swift.
"""
from __future__ import annotations

import datetime
import io
import json
import os
import runpy
import shutil
import subprocess
import sys
import traceback
from decimal import Decimal
from pathlib import Path
from typing import Any

from beancount.core import amount as amount_mod
from beancount.core import data
from beancount.core.number import MISSING
from beancount.core.position import Cost, CostSpec
from beancount.parser import printer
import beangulp
from beangulp.extract import DUPLICATE

_SHIMS_INSTALLED = False
_ORIG_WHICH = shutil.which
_ORIG_RUN = subprocess.run


def _native_pdf_extract(payload: dict[str, Any]) -> dict[str, Any] | None:
    try:
        import _ledger_native  # type: ignore

        raw = _ledger_native.pdf_extract(json.dumps(payload))
        return json.loads(raw)
    except ImportError:
        pass

    cache_path = os.environ.get("LEDGER_PDF_CACHE")
    if cache_path and os.path.isfile(cache_path):
        with open(cache_path, "r", encoding="utf-8") as fp:
            cache = json.load(fp)
        key = str(Path(payload["path"]).resolve())
        entry = cache.get(key) or cache.get(payload["path"])
        if entry is not None:
            layout = bool(payload.get("layout", False))
            first_page = payload.get("firstPage")
            last_page = payload.get("lastPage")
            no_page_breaks = bool(payload.get("noPageBreaks", False))
            pages = entry.get("layoutPages" if layout else "plainPages")
            if pages is not None:
                start = max(0, int(first_page) - 1) if first_page else 0
                end = min(len(pages), int(last_page)) if last_page else len(pages)
                sep = "\n" if no_page_breaks else "\f"
                return {"ok": True, "text": sep.join(pages[start:end])}
            text_key = "pdftotextLayout" if layout else "pdftotextPlain"
            if text_key in entry:
                return {"ok": True, "text": entry[text_key]}
    return None


def _has_native_pdf() -> bool:
    try:
        import _ledger_native  # noqa: F401
        return True
    except ImportError:
        return bool(os.environ.get("LEDGER_PDF_CACHE"))


def _parse_pdftotext_args(args: list[str]) -> tuple[str, str, dict[str, Any]]:
    layout = False
    raw = False
    no_page_breaks = False
    first_page: int | None = None
    last_page: int | None = None
    positionals: list[str] = []

    i = 1
    while i < len(args):
        tok = str(args[i])
        if tok == "-layout":
            layout = True
        elif tok == "-raw":
            raw = True
        elif tok == "-nopgbrk":
            no_page_breaks = True
        elif tok == "-f" and i + 1 < len(args):
            i += 1
            first_page = int(args[i])
        elif tok == "-l" and i + 1 < len(args):
            i += 1
            last_page = int(args[i])
        elif tok in ("-enc", "-eol", "-opw", "-upw", "-x", "-y", "-W", "-H", "-r", "-fixed") and i + 1 < len(args):
            i += 1
        elif tok == "-" or not tok.startswith("-"):
            positionals.append(tok)
        i += 1

    if not positionals:
        raise ValueError("pdftotext: missing input PDF path")
    pdf_path = positionals[0]
    out_path = positionals[1] if len(positionals) > 1 else "-"
    opts: dict[str, Any] = {
        "path": pdf_path,
        "mode": "pdftotext",
        "layout": layout,
        "raw": raw,
        "noPageBreaks": no_page_breaks,
    }
    if first_page is not None:
        opts["firstPage"] = first_page
    if last_page is not None:
        opts["lastPage"] = last_page
    return pdf_path, out_path, opts


def _install_shims() -> None:
    global _SHIMS_INSTALLED
    if _SHIMS_INSTALLED:
        return

    def shimmed_which(cmd, mode=os.F_OK | os.X_OK, path=None):
        if isinstance(cmd, (str, os.PathLike)) and Path(cmd).name == "pdftotext":
            if _has_native_pdf():
                return "/usr/local/bin/pdftotext"
        return _ORIG_WHICH(cmd, mode=mode, path=path)

    def shimmed_run(args, *popenargs, **kwargs):
        cmd_list = args if isinstance(args, (list, tuple)) else [args]
        if cmd_list and isinstance(cmd_list[0], (str, os.PathLike)) and Path(cmd_list[0]).name == "pdftotext":
            if _has_native_pdf():
                check = kwargs.get("check", False)
                text_mode = bool(kwargs.get("text") or kwargs.get("universal_newlines") or kwargs.get("encoding"))
                try:
                    _pdf_path, out_path, payload = _parse_pdftotext_args([str(a) for a in cmd_list])
                    resp = _native_pdf_extract(payload)
                    if resp is None or not resp.get("ok"):
                        err_msg = (resp or {}).get("error") or "pdftotext failed"
                        if check:
                            raise subprocess.CalledProcessError(1, args, output="", stderr=err_msg)
                        return subprocess.CompletedProcess(
                            args,
                            1,
                            stdout="" if text_mode else b"",
                            stderr=err_msg if text_mode else err_msg.encode("utf-8"),
                        )
                    extracted = resp.get("text", "")
                    if out_path != "-":
                        Path(out_path).write_text(extracted, encoding="utf-8")
                        stdout_val = "" if text_mode else b""
                    else:
                        stdout_val = extracted if text_mode else extracted.encode("utf-8")
                    stderr_val = "" if text_mode else b""
                    return subprocess.CompletedProcess(args, 0, stdout=stdout_val, stderr=stderr_val)
                except subprocess.CalledProcessError:
                    raise
                except Exception as exc:
                    err_msg = str(exc)
                    if check:
                        raise subprocess.CalledProcessError(1, args, output="", stderr=err_msg)
                    return subprocess.CompletedProcess(
                        args,
                        1,
                        stdout="" if text_mode else b"",
                        stderr=err_msg if text_mode else err_msg.encode("utf-8"),
                    )
        return _ORIG_RUN(args, *popenargs, **kwargs)

    shutil.which = shimmed_which
    subprocess.run = shimmed_run
    _SHIMS_INSTALLED = True


def _clear_workspace_modules(workspace_dirs: list[Path]) -> None:
    resolved_dirs = [str(d.resolve()) for d in workspace_dirs]
    to_remove = []
    for mod_name, mod in list(sys.modules.items()):
        mod_file = getattr(mod, "__file__", None)
        if mod_file:
            try:
                resolved = str(Path(mod_file).resolve())
            except Exception:
                resolved = str(mod_file)
            if any(resolved.startswith(d) for d in resolved_dirs):
                to_remove.append(mod_name)
                continue
        # Also evict top-level `importers` packages staged from a previous temp dir.
        if mod_name == "importers" or mod_name.startswith("importers."):
            to_remove.append(mod_name)
    for mod_name in to_remove:
        sys.modules.pop(mod_name, None)


def _load_import_config(config_path: str, ledger_root: str | None = None):
    cfg = Path(config_path).resolve()
    cfg_dir = cfg.parent
    roots = [cfg_dir]
    if ledger_root:
        roots.append(Path(ledger_root).resolve())

    _clear_workspace_modules(roots)

    original_sys_path = list(sys.path)
    original_cwd = os.getcwd()
    try:
        # Remove stale temp paths from prior staged runs so sibling packages resolve fresh.
        sys.path = [p for p in sys.path if "ledger-import-stage-" not in p]
        if ledger_root and str(Path(ledger_root).resolve()) not in sys.path:
            sys.path.insert(0, str(Path(ledger_root).resolve()))
        if str(cfg_dir) not in sys.path:
            sys.path.insert(0, str(cfg_dir))
        os.chdir(str(Path(ledger_root).resolve() if ledger_root else cfg_dir))
        namespace = runpy.run_path(str(cfg), run_name="ledger_import_config")
    finally:
        os.chdir(original_cwd)

    raw_importers = namespace.get("CONFIG")
    if raw_importers is None:
        raw_importers = namespace.get("importers")
    if raw_importers is None:
        raise ValueError(f"{cfg.name} does not define CONFIG or importers")

    importers: list[beangulp.Importer] = []
    for item in raw_importers:
        if isinstance(item, beangulp.Importer):
            importers.append(item)
        elif isinstance(item, beangulp.ImporterProtocol):
            importers.append(beangulp.Adapter(item))
        else:
            raise TypeError(f"Unsupported importer in CONFIG: {type(item)!r}")

    hooks = list(namespace.get("HOOKS") or ())
    # Keep newly loaded workspace paths only during this request; restore sys.path afterward.
    return importers, hooks, original_sys_path


def _parse_iso_date(value: str | None) -> datetime.date | None:
    if not value:
        return None
    return datetime.date.fromisoformat(value)


def _deserialize_existing(items: list[dict[str, Any]]) -> list[data.Directive]:
    existing: list[data.Directive] = []
    for item in items:
        kind = item.get("kind", "transaction")
        d = datetime.date.fromisoformat(item["date"])
        meta: dict[str, Any] = {
            "filename": item.get("path", ""),
            "lineno": int(item.get("line", 0)),
        }
        for k, v in (item.get("meta") or {}).items():
            if k == "date" and isinstance(v, str):
                try:
                    meta[k] = datetime.date.fromisoformat(v)
                    continue
                except ValueError:
                    pass
            meta[k] = v

        if kind == "transaction":
            postings: list[data.Posting] = []
            for p in item.get("postings", []):
                units = None
                if p.get("number") is not None and p.get("currency"):
                    units = amount_mod.Amount(Decimal(str(p["number"])), str(p["currency"]))

                cost = None
                c = p.get("cost")
                if c:
                    c_cur = c.get("currency")
                    c_date = _parse_iso_date(c.get("date"))
                    c_label = c.get("label")
                    if c.get("number") is not None and c_cur:
                        cost = Cost(Decimal(str(c["number"])), str(c_cur), c_date, c_label)
                    else:
                        per = Decimal(str(c["per"])) if c.get("per") is not None else None
                        total = Decimal(str(c["total"])) if c.get("total") is not None else None
                        cost = CostSpec(per, total, c_cur, c_date, c_label, bool(c.get("merge", False)))

                price = None
                pr = p.get("price")
                if pr and pr.get("number") is not None and pr.get("currency"):
                    price = amount_mod.Amount(Decimal(str(pr["number"])), str(pr["currency"]))

                p_meta = None
                raw_pm = p.get("meta")
                if raw_pm:
                    p_meta = {}
                    for k, v in raw_pm.items():
                        if k == "date" and isinstance(v, str):
                            try:
                                p_meta[k] = datetime.date.fromisoformat(v)
                                continue
                            except ValueError:
                                pass
                        p_meta[k] = v

                postings.append(
                    data.Posting(
                        str(p["account"]),
                        units,
                        cost,
                        price,
                        p.get("flag"),
                        p_meta,
                    )
                )

            tags = frozenset(t.lstrip("#") for t in (item.get("tags") or ()) if t.startswith("#") or not t.startswith("^"))
            links = frozenset(t.lstrip("^") for t in (item.get("tags") or ()) if t.startswith("^"))
            payee = item.get("payee")
            if payee == "":
                payee = None
            narration = item.get("narration")
            if narration == "":
                narration = ""
            existing.append(
                data.Transaction(
                    meta,
                    d,
                    item.get("flag") or "*",
                    payee,
                    narration,
                    tags,
                    links,
                    postings,
                )
            )
        elif kind == "balance":
            amt = amount_mod.Amount(Decimal(str(item["number"])), str(item["currency"]))
            tol = Decimal(str(item["tolerance"])) if item.get("tolerance") is not None else None
            existing.append(data.Balance(meta, d, str(item["account"]), amt, tol, None))
        elif kind == "note":
            existing.append(data.Note(meta, d, str(item["account"]), str(item.get("comment", ""))))

    return existing


def _serialize_meta_dict(meta: dict[str, Any] | None) -> list[dict[str, str]]:
    if not meta:
        return []
    out: list[dict[str, str]] = []
    for k, v in meta.items():
        if k in ("filename", "lineno") or k.startswith("__") or v is None:
            continue
        if isinstance(v, datetime.date):
            val = v.isoformat()
        elif isinstance(v, Decimal):
            val = format(v, "f")
        elif isinstance(v, bool):
            val = "TRUE" if v else "FALSE"
        else:
            val = str(v)
        out.append({"key": str(k), "value": val, "line": f"  {k}: {printer._format_meta_value(v)}"})
    return out


def _summarize_duplicate(dup: Any) -> dict[str, Any] | None:
    if not dup or dup is True:
        return None
    if isinstance(dup, data.Transaction):
        title = dup.payee or dup.narration or "Transaction"
        if dup.payee and dup.narration:
            title = f"{dup.payee} · {dup.narration}"
        first_amt = ""
        for p in dup.postings:
            if p.units is not None and p.units is not MISSING and p.units.number is not None:
                first_amt = f"{p.account} {p.units}"
                break
        meta = dup.meta or {}
        return {
            "date": dup.date.isoformat(),
            "payee": dup.payee or "",
            "narration": dup.narration or "",
            "title": title,
            "summary": first_amt,
            "path": str(meta.get("filename") or ""),
            "line": int(meta.get("lineno") or 0),
        }
    return None


def _serialize_entry(entry: data.Directive) -> dict[str, Any]:
    dup_obj = (entry.meta or {}).get(DUPLICATE)
    is_dup = bool(dup_obj)
    dup_info = _summarize_duplicate(dup_obj)
    formatted = printer.format_entry(entry).strip()

    if isinstance(entry, data.Transaction):
        postings_json = []
        for p in entry.postings:
            has_units = p.units is not None and p.units is not MISSING and p.units.number is not None and p.units.currency
            num_str = format(p.units.number, "f") if has_units else None
            cur_str = str(p.units.currency) if has_units else None
            ann = printer.format_posting_annotation(p)
            postings_json.append({
                "account": p.account,
                "number": num_str,
                "currency": cur_str,
                "annotation": ann,
                "flag": p.flag,
                "meta": _serialize_meta_dict(p.meta),
            })

        tags = [f"#{t.lstrip('#')}" for t in sorted(entry.tags or ())] + [
            f"^{l.lstrip('^')}" for l in sorted(entry.links or ())
        ]
        return {
            "kind": "transaction",
            "date": entry.date.isoformat(),
            "flag": entry.flag or "*",
            "payee": entry.payee or "",
            "narration": entry.narration or "",
            "tags": tags,
            "meta": _serialize_meta_dict(entry.meta),
            "postings": postings_json,
            "isDuplicate": is_dup,
            "duplicateOf": dup_info,
            "formatted": formatted,
        }

    if isinstance(entry, data.Balance):
        return {
            "kind": "balance",
            "date": entry.date.isoformat(),
            "account": entry.account,
            "number": format(entry.amount.number, "f") if entry.amount and entry.amount.number is not None else "",
            "currency": entry.amount.currency if entry.amount else "",
            "isDuplicate": is_dup,
            "duplicateOf": dup_info,
            "formatted": formatted,
        }

    if isinstance(entry, data.Note):
        return {
            "kind": "note",
            "date": entry.date.isoformat(),
            "account": entry.account,
            "comment": entry.comment,
            "isDuplicate": is_dup,
            "duplicateOf": dup_info,
            "formatted": formatted,
        }

    return {
        "kind": "other",
        "date": entry.date.isoformat(),
        "isDuplicate": is_dup,
        "duplicateOf": dup_info,
        "formatted": formatted,
    }


def _importer_display_name(importer: beangulp.Importer) -> str:
    full = importer.name
    return full.rsplit(".", 1)[-1] if "." in full else full


def run_request(request_json: str) -> str:
    _install_shims()
    stdout_buf = io.StringIO()
    stderr_buf = io.StringIO()
    orig_stdout, orig_stderr = sys.stdout, sys.stderr
    original_sys_path = None
    try:
        sys.stdout = stdout_buf
        sys.stderr = stderr_buf
        req = json.loads(request_json)
        action = req.get("action", "identify_and_extract")
        config_path = req["configPath"]
        ledger_root = req.get("ledgerRoot")
        filepath = req["filePath"]
        requested_importer = req.get("importerName")
        existing_items = req.get("existing", [])

        importers, hooks, original_sys_path = _load_import_config(config_path, ledger_root)

        importer_infos: list[dict[str, Any]] = []
        matched_importers: list[beangulp.Importer] = []
        by_name: dict[str, beangulp.Importer] = {}

        for imp in importers:
            name = imp.name
            by_name[name] = imp
            matched = False
            imp_error = None
            account = None
            file_date = None
            suggested_filename = None
            try:
                matched = bool(imp.identify(filepath))
            except Exception as exc:
                imp_error = str(exc)

            if matched:
                matched_importers.append(imp)
                try:
                    account = imp.account(filepath)
                except Exception:
                    account = None
                try:
                    d = imp.date(filepath)
                    file_date = d.isoformat() if isinstance(d, datetime.date) else None
                except Exception:
                    file_date = None
                try:
                    suggested_filename = imp.filename(filepath)
                except Exception:
                    suggested_filename = None

            importer_infos.append({
                "name": name,
                "shortName": _importer_display_name(imp),
                "matched": matched,
                "account": account,
                "date": file_date,
                "filename": suggested_filename,
                "error": imp_error,
            })

        selected: beangulp.Importer | None = None
        if requested_importer:
            selected = by_name.get(requested_importer)
            if selected is None:
                raise ValueError(f"Unknown importer: {requested_importer}")
        elif matched_importers:
            selected = matched_importers[0]

        if action == "identify" or selected is None:
            return json.dumps({
                "ok": True,
                "importers": importer_infos,
                "selectedImporter": selected.name if selected else None,
                "entries": [],
                "stdout": stdout_buf.getvalue(),
                "stderr": stderr_buf.getvalue(),
            })

        existing = _deserialize_existing(existing_items)
        existing_snapshot = list(existing)

        account = None
        try:
            account = selected.account(filepath)
        except Exception:
            account = None

        entries = beangulp.extract.extract_from_file(selected, filepath, existing_snapshot)
        # Deduplicate using a shallow copy of existing so existing is never mutated.
        selected.deduplicate(entries, list(existing_snapshot))

        if hooks:
            extracted = [(filepath, entries, account or "", selected)]
            for hook in hooks:
                extracted = hook(extracted, existing_snapshot)
            if extracted:
                entries = list(extracted[0][1])
            else:
                entries = []

        serialized = [_serialize_entry(e) for e in entries]
        return json.dumps({
            "ok": True,
            "importers": importer_infos,
            "selectedImporter": selected.name,
            "selectedAccount": account,
            "entries": serialized,
            "stdout": stdout_buf.getvalue(),
            "stderr": stderr_buf.getvalue(),
        })
    except Exception as exc:
        return json.dumps({
            "ok": False,
            "error": str(exc),
            "errorType": type(exc).__name__,
            "traceback": traceback.format_exc(),
            "stdout": stdout_buf.getvalue(),
            "stderr": stderr_buf.getvalue(),
        })
    finally:
        sys.stdout = orig_stdout
        sys.stderr = orig_stderr
        if original_sys_path is not None:
            sys.path = original_sys_path


def main() -> None:
    request_json = sys.stdin.read()
    response_json = run_request(request_json)
    sys.stdout.write(response_json)


if __name__ == "__main__":
    main()
