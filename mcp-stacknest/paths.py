# SPDX-License-Identifier: MIT
"""Checks that keep file paths the MCP receives under the allowed roots (STACKNEST_MCP_PATH_ROOTS).

Roots and paths are both resolved with os.path.realpath before comparing; a checked path is returned resolved.
Names are compared in Unicode NFC, because macOS often stores folder names decomposed (NFD) while settings and
arguments are usually composed. Returned paths keep the spelling realpath gave. Letter case still matters."""
from __future__ import annotations

import os
import sys
import unicodedata

_ENV_NAME = "STACKNEST_MCP_PATH_ROOTS"


class PathNotAllowed(ValueError):
    """The path is not absolute or lies outside every allowed root."""
    def __init__(self, path: str):
        self.path = path
        super().__init__(f"Path is outside the allowed roots ({_ENV_NAME}): {path}")


def parse_roots(env_value: str | None) -> list[str]:
    """Turn a `:`-separated value into resolved roots. Relative and empty entries are dropped with one
    stderr line each; if every entry is dropped the result is empty (the same as unset)."""
    if not env_value:
        return []
    roots: list[str] = []
    for entry in env_value.split(":"):
        if not entry:
            print(f"stacknest MCP: ignoring an empty {_ENV_NAME} entry.", file=sys.stderr)
            continue
        if not os.path.isabs(entry):
            print(f"stacknest MCP: ignoring {_ENV_NAME} entry {entry!r} because it is not an absolute path.",
                  file=sys.stderr)
            continue
        roots.append(os.path.realpath(entry))
    return roots


def nfc(path: str) -> str:
    """`path` in Unicode NFC, for comparing only."""
    return unicodedata.normalize("NFC", path)


def _is_under(resolved: str, root: str) -> bool:
    resolved, root = nfc(resolved), nfc(root)
    # A root of "/" already ends with the separator; joining with "" adds one only when it is missing.
    return resolved == root or resolved.startswith(os.path.join(root, ""))


def check_under_roots(path: str, roots: list[str]) -> str:
    """Return the resolved path if `path` is absolute and resolves to a root or somewhere under one;
    otherwise raise PathNotAllowed. A path that does not exist yet is judged by the same rule."""
    if not path or not os.path.isabs(path):
        raise PathNotAllowed(path)
    resolved = os.path.realpath(path)
    if any(_is_under(resolved, root) for root in roots):
        return resolved
    raise PathNotAllowed(path)
