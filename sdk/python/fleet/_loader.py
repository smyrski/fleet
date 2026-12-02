"""Load a script by path without putting its directory on ``sys.path``.

The script may import the ``fleet`` package and the standard library plus whatever was
baked into the bundle's dependency layer; it may not pick up sibling modules by accident
(the ``-I`` spirit: a planted ``json.py`` next to the script never shadows the real one).
The scripts server runs the interpreter with ``-P -s`` (no cwd on sys.path, no user site)
for the same reason; ``-I`` itself would also drop PYTHONPATH, which the local toolchain
uses to find this package before it is installed in the sandbox image.
"""

from __future__ import annotations

import importlib.util
import inspect
import os
import sys
import types
from collections.abc import Callable
from typing import Any

from fleet._tool import ATTRIBUTE, ToolSpec


def load_script(path: str) -> types.ModuleType:
    if not os.path.isfile(path):
        raise ImportError(f"script not found: {path}")
    spec = importlib.util.spec_from_file_location("fleet_script", path)
    if spec is None or spec.loader is None:
        raise ImportError(f"cannot load script {path}")
    module = importlib.util.module_from_spec(spec)
    saved = list(sys.path)
    try:
        # spec_from_file_location does not touch sys.path, but the script might; restore after.
        spec.loader.exec_module(module)
    finally:
        sys.path[:] = saved
    return module


def tools_in(module: types.ModuleType) -> list[tuple[str, Callable[..., Any], ToolSpec]]:
    found = []
    for attr, value in vars(module).items():
        spec = getattr(value, ATTRIBUTE, None)
        if isinstance(spec, ToolSpec) and inspect.isfunction(value):
            found.append((spec.name or attr, value, spec))
    return found
