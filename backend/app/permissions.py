from functools import lru_cache

from fastapi import Depends, HTTPException

from .context import Context, get_context


def require_member(ctx: Context = Depends(get_context)) -> Context:
    """Any active member of the active organization."""
    return ctx


@lru_cache(maxsize=None)
def require_permission(permission: str):
    """Route dependency: the caller's role in their active organization must hold
    `permission` (a key from the permissions catalog). Anything else is denied.

    Cached, so each permission maps to a single dependency function; the
    route-guard test reads `required_permission` from it."""
    def dependency(ctx: Context = Depends(get_context)) -> Context:
        if not ctx.can(permission):
            raise HTTPException(403, f"This action needs the {permission} permission")
        return ctx

    dependency.required_permission = permission
    dependency.__name__ = f"require_{permission.replace('.', '_')}"
    return dependency
