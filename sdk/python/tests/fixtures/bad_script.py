"""Script whose tool cannot be introspected (untyped parameter)."""

from fleet import tool


@tool
def untyped(x) -> str:  # noqa: ANN001 - intentionally untyped
    """Untyped."""
    return str(x)
