from uuid import UUID

from fastapi import APIRouter, Depends
from postgrest.exceptions import APIError

from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_member, require_permission
from ..schemas.roles import RoleCreate, RoleUpdate

router = APIRouter(tags=["roles"])


@router.get("/permissions")
def list_permissions(ctx: Context = Depends(require_member)):
    """The platform permission catalog, grouped by module in display order."""
    return (get_service_client().table("permissions").select("key,module,label,description")
            .order("sort_order").execute().data)


def _roles(organization_id: str) -> list[dict]:
    db = get_service_client()
    roles = (db.table("roles").select("id,key,name,description,is_system")
             .eq("organization_id", organization_id).order("is_system", desc=True).order("name")
             .execute().data)
    grants = (db.table("role_permissions").select("role_id,permission_key")
              .eq("organization_id", organization_id).execute().data)
    members = (db.table("memberships").select("role")
               .eq("organization_id", organization_id).eq("is_active", True).execute().data)
    by_role: dict[str, list[str]] = {}
    for grant in grants:
        by_role.setdefault(grant["role_id"], []).append(grant["permission_key"])
    counts: dict[str, int] = {}
    for member in members:
        counts[member["role"]] = counts.get(member["role"], 0) + 1
    return [{**role, "permissions": sorted(by_role.get(role["id"], [])), "member_count": counts.get(role["key"], 0)}
            for role in roles]


def _role(organization_id: str, role_id: str) -> dict:
    return next(role for role in _roles(organization_id) if role["id"] == role_id)


@router.get("/roles")
def list_roles(ctx: Context = Depends(require_member)):
    """The organization's roles with their permissions and member counts. Every member
    may see them: they are needed to pick a role and to understand one's own access."""
    return _roles(ctx.organization_id)


@router.post("/roles", status_code=201)
def create_role(body: RoleCreate, ctx: Context = Depends(require_permission("roles.manage"))):
    try:
        role = get_service_client().rpc("fn_create_role", {
            "p_organization_id": ctx.organization_id, "p_name": body.name, "p_description": body.description,
            "p_permissions": body.permissions, "p_actor": ctx.user_id,
        }).execute().data[0]
    except APIError as exc:
        raise db_error(exc) from exc
    return _role(ctx.organization_id, role["id"])


@router.patch("/roles/{role_id}")
def update_role(role_id: UUID, body: RoleUpdate, ctx: Context = Depends(require_permission("roles.manage"))):
    changes = body.model_dump(exclude_unset=True)
    try:
        get_service_client().rpc("fn_update_role", {
            "p_organization_id": ctx.organization_id, "p_role_id": str(role_id),
            "p_name": changes.get("name"), "p_description": changes.get("description"),
            "p_permissions": changes.get("permissions"), "p_actor": ctx.user_id,
        }).execute()
    except APIError as exc:
        raise db_error(exc) from exc
    return _role(ctx.organization_id, str(role_id))


@router.delete("/roles/{role_id}", status_code=204)
def delete_role(role_id: UUID, ctx: Context = Depends(require_permission("roles.manage"))):
    try:
        get_service_client().rpc("fn_delete_role", {
            "p_organization_id": ctx.organization_id, "p_role_id": str(role_id), "p_actor": ctx.user_id,
        }).execute()
    except APIError as exc:
        raise db_error(exc) from exc
