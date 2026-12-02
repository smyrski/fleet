"""Fleet script SDK.

Decorate a plain function with ``@tool`` and Fleet exposes it as an MCP tool on the
agent-local ``scripts`` server. The input schema is derived from the type hints, the
description from the docstring; nothing is hand-written.

    from fleet import tool

    @tool(timeout="30s")
    def crash_signature(logs: str, max_frames: int = 20) -> dict:
        \"\"\"Classify a container crash from its last log lines.\"\"\"
        ...
"""

from fleet._tool import ToolSpec, tool

__all__ = ["ToolSpec", "tool"]
