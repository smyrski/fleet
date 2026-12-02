"""Example Python script shipped by an agent bundle (design §9.4)."""

import time

from fleet import tool


@tool(timeout="5s")
def crash_signature(logs: str, max_frames: int = 20) -> dict:
    """Classify a container crash from its last log lines."""
    kind = "oom" if "OOM" in logs else "unknown"
    return {"kind": kind, "frames": min(max_frames, len(logs.splitlines()))}


@tool(timeout="1s")
def slow(seconds: float) -> str:
    """Sleep for a while (used to test timeouts)."""
    time.sleep(seconds)
    return "done"


@tool
def big(size: int) -> str:
    """Return a string of the requested size (used to test output caps)."""
    return "x" * size


@tool
def boom(message: str) -> str:
    """Always raises (used to test error relay)."""
    raise RuntimeError(message)
