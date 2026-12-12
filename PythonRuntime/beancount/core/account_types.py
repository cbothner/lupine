"""Account root type helpers matching beancount.core.account_types."""
from __future__ import annotations

from typing import NamedTuple


class AccountTypes(NamedTuple):
    assets: str
    liabilities: str
    equity: str
    income: str
    expenses: str


DEFAULT_ACCOUNT_TYPES = AccountTypes("Assets", "Liabilities", "Equity", "Income", "Expenses")


def get_account_type(account_name: str) -> str:
    return account_name.split(":", 1)[0]


def is_balance_sheet_account(account_name: str, account_types: AccountTypes = DEFAULT_ACCOUNT_TYPES) -> bool:
    root = get_account_type(account_name)
    return root in (account_types.assets, account_types.liabilities, account_types.equity)


def is_income_statement_account(account_name: str, account_types: AccountTypes = DEFAULT_ACCOUNT_TYPES) -> bool:
    root = get_account_type(account_name)
    return root in (account_types.income, account_types.expenses)
