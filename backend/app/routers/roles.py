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
    # One query: each role with its permissions and active members embedded.
    roles = (get_service_client().table("roles")
             .select("id,key,name,description,is_system,role_permissions(permission_key),memberships(user_id)")
             .eq("organization_id", organization_id).eq("memberships.is_active", True)
             .order("is_system", desc=True).order("name").execute().data)
    return [{"id": role["id"], "key": role["key"], "name": role["name"], "description": role["description"],
             "is_system": role["is_system"],
             "permissions": sorted(grant["permission_key"] for grant in role["role_permissions"]),
             "member_count": len(role["memberships"])}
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
