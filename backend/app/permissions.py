from functools import lru_cache

from fastapi import Depends, HTTPException

from .context import Context, get_context
from .db import get_service_client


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


def require_visible_project(ctx: Context, project_id) -> None:
    """404 unless the project is the organization's and the caller may see it: on
    its team, or holding View all / Manage all projects. For routes that take a
    project_id for project-level rules or settings."""
    if not project_id:
        return
    db = get_service_client()
    found = (db.table("projects").select("id").eq("id", str(project_id))
             .eq("organization_id", ctx.organization_id).execute().data)
    if not found or not db.rpc("fn_user_can_see_project", {
            "p_organization_id": ctx.organization_id, "p_project_id": str(project_id),
            "p_user": ctx.user_id}).execute().data:
        raise HTTPException(404, "Record not found")
