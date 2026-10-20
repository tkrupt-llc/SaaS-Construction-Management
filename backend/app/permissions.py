from fastapi import Depends, HTTPException

from .context import Context, get_context


def require_member(ctx: Context = Depends(get_context)) -> Context:
    return ctx


def require_admin(ctx: Context = Depends(get_context)) -> Context:
    """Phase 1 role gate; replace role lookup with permission checks in Phase 2."""
    if ctx.role != "admin":
        raise HTTPException(403, "Organization admin role required")
    return ctx
