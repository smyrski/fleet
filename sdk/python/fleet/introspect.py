"""``python3 -m fleet.introspect <script.py>``: print the tool manifest for a script.

Output is a JSON array, one entry per ``@tool`` function:

    [{"name": "crash_signature",
      "description": "Classify a container crash from its last log lines.",
      "input_schema": {"type": "object", "properties": {...}, "required": [...]},
      "timeout": "30s",            # only when declared
      "credentials": ["loki"]}]    # only when declared

This is the contract the Fleet controller and the scripts MCP server rely on; the Ruby SDK
(``Fleet::SDK.introspect``) prints the same shape.
"""

from __future__ import annotations

import json
import sys
from typing import Any

from fleet._loader import load_script, tools_in
from fleet._schema import description_of, input_schema


def introspect(path: str) -> list[dict[str, Any]]:
    entries = []
    for name, func, spec in tools_in(load_script(path)):
        entry: dict[str, Any] = {
            "name": name,
            "description": description_of(func),
            "input_schema": input_schema(func),
        }
        if spec.timeout is not None:
            entry["timeout"] = spec.timeout
        if spec.credentials:
            entry["credentials"] = list(spec.credentials)
        entries.append(entry)
    return entries


def main(argv: list[str] | None = None, stdout: Any = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    stdout = stdout or sys.stdout
    if len(args) != 1:
        print("usage: python3 -m fleet.introspect <script.py>", file=sys.stderr)
        return 2
    try:
        print(json.dumps(introspect(args[0])), file=stdout)
    except Exception as exc:  # noqa: BLE001 - report every failure as JSON for the controller
        print(json.dumps({"error": f"{type(exc).__name__}: {exc}"}), file=stdout)
        return 1
    return 0


if __name__ == "__main__":  # pragma: no cover
    sys.exit(main())
