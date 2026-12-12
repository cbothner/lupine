"""Directive getters matching beancount.core.getters."""
from __future__ import annotations

from beancount.core import data


def get_accounts(entries: data.Entries) -> set[str]:
    accounts: set[str] = set()
    for entry in entries:
        if isinstance(entry, data.Transaction):
            for posting in entry.postings:
                accounts.add(posting.account)
        elif hasattr(entry, "account") and isinstance(entry.account, str):
            accounts.add(entry.account)
    return accounts


def get_all_tags(entries: data.Entries) -> list[str]:
    tags: set[str] = set()
    for entry in entries:
        tags.update(getattr(entry, "tags", ()) or ())
    return sorted(tags)


def get_all_payees(entries: data.Entries) -> list[str]:
    payees: set[str] = set()
    for entry in entries:
        if isinstance(entry, data.Transaction) and entry.payee:
            payees.add(entry.payee)
    return sorted(payees)


def get_all_links(entries: data.Entries) -> list[str]:
    links: set[str] = set()
    for entry in entries:
        links.update(getattr(entry, "links", ()) or ())
    return sorted(links)
