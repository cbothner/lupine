"""Minimal DisplayContext stub matching beancount.core.display_context."""
from __future__ import annotations


class DisplayContext:
    def build(self, **kwargs):
        return self


DEFAULT_DISPLAY_CONTEXT = DisplayContext()
