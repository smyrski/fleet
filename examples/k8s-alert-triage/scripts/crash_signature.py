"""Classify a container crash from its last log lines.

Exposed to the agent as the MCP tool ``scripts__crash_signature`` (design §9.4). The
input schema is derived from the type hints and this docstring by ``fleet.introspect``.
"""

import re

from fleet import tool

PATTERNS = {
    "oom": re.compile(
        r"out ?of ?memory|OutOfMemoryError|OOMKilled|killed process|cannot allocate memory|GC overhead limit",
        re.I,
    ),
    "panic": re.compile(r"panic:|fatal error:|segmentation fault|Traceback \(most recent call last\)", re.I),
    "dependency": re.compile(r"connection refused|i/o timeout|no such host|ECONNREFUSED|503 Service", re.I),
    "config": re.compile(r"missing required|unknown flag|invalid configuration|no such file or directory", re.I),
}


@tool(timeout="30s")
def crash_signature(logs: str, max_frames: int = 20) -> dict:
    """Classify a container crash from its last log lines.

    Returns the crash kind (oom, panic, dependency, config or unknown), the first line
    that matched, and up to ``max_frames`` trailing lines as the supporting frame.
    """
    lines = [line.rstrip() for line in logs.splitlines() if line.strip()]
    for kind, pattern in PATTERNS.items():
        for line in reversed(lines):
            if pattern.search(line):
                return {"kind": kind, "match": line, "frame": lines[-max_frames:]}
    return {"kind": "unknown", "match": None, "frame": lines[-max_frames:]}
