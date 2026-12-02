"""``python3 -m fleet.run <script.py> <tool>``: run one tool.

Reads a JSON object of arguments on stdin, prints the JSON result (dict, list, str, number
or bool) on stdout. Any exception prints ``{"error": "<class>: <message>"}`` on stdout and
exits non-zero, so the scripts server can relay it as a tool error.
"""

from __future__ import annotations

import json
import sys
from typing import Any

from fleet._loader import load_script, tools_in


def run(path: str, tool_name: str, arguments: dict[str, Any]) -> Any:
    if not isinstance(arguments, dict):
        raise TypeError("arguments must be a JSON object")
    for name, func, _spec in tools_in(load_script(path)):
        if name == tool_name:
            return func(**arguments)
    raise LookupError(f"no tool named {tool_name!r} in {path}")


def main(argv: list[str] | None = None, stdin: Any = None, stdout: Any = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    stdin = stdin or sys.stdin
    stdout = stdout or sys.stdout
    if len(args) != 2:
        print("usage: python3 -m fleet.run <script.py> <tool>", file=sys.stderr)
        return 2
    try:
        raw = stdin.read()
        arguments = json.loads(raw) if raw.strip() else {}
        result = run(args[0], args[1], arguments)
        print(json.dumps(result, default=str), file=stdout)
    except Exception as exc:  # noqa: BLE001 - every failure becomes a JSON error for the caller
        print(json.dumps({"error": f"{type(exc).__name__}: {exc}"}), file=stdout)
        return 1
    return 0


if __name__ == "__main__":  # pragma: no cover
    sys.exit(main())
