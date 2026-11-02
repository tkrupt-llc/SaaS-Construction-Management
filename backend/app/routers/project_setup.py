from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException
from postgrest.exceptions import APIError
from pydantic import BaseModel, Field

from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_member, require_permission

# Task 7.1: the company's project setup — project types (each with the work
# phases a new project starts with) and project roles. Anyone may read it
# (the create-project form needs it); changing it needs Manage project setup.
# Registered before the projects router, so "setup" is not read as a project id.
router = APIRouter(prefix="/projects/setup", tags=["projects"])

SETUP = "projects.setup"


class TypeIn(BaseModel):
    name: str = Field(min_length=1, max_length=100)
    is_active: bool = True
    phases: list[str] = Field(min_length=1, max_length=30)   # starter phase names, in order


class RoleIn(BaseModel):
    name: str = Field(min_length=1, max_length=100)
    manages_project: bool = False   # holders may edit the project and its team
    is_active: bool = True


class OrderIn(BaseModel):
    types: list[UUID] | None = Field(default=None, max_length=200)
    roles: list[UUID] | None = Field(default=None, max_length=200)


def _rpc(name: str, params: dict):
    try:
        return get_service_client().rpc(name, params).execute().data
    except APIError as exc:
        raise db_error(exc) from exc


def _types(organization_id: str) -> list[dict]:
    db = get_service_client()
    types = (db.table("project_types").select("id,name,sort_order,is_active").eq("organization_id", organization_id)
             .order("sort_order").order("name").execute().data)
    phases = (db.table("project_type_phases").select("id,project_type_id,name,position")
              .eq("organization_id", organization_id).order("position").execute().data)
    used = {p["project_type_id"] for p in db.table("projects").select("project_type_id")
            .eq("organization_id", organization_id).not_.is_("project_type_id", "null").execute().data}
    return [{**t, "in_use": t["id"] in used,
             "phases": [{"id": p["id"], "name": p["name"], "position": p["position"]}
                        for p in phases if p["project_type_id"] == t["id"]]} for t in types]


def _roles(organization_id: str) -> list[dict]:
    db = get_service_client()
    roles = (db.table("project_roles").select("id,key,name,manages_project,sort_order,is_active")
             .eq("organization_id", organization_id).order("sort_order").order("name").execute().data)
    used = {r["project_role_id"] for r in db.table("project_member_roles").select("project_role_id")
            .eq("organization_id", organization_id).execute().data}
    return [{**r, "in_use": r["id"] in used} for r in roles]


def _one(rows: list[dict], row_id: str) -> dict:
    found = next((r for r in rows if r["id"] == row_id), None)
    if found is None:
        raise HTTPException(404, "Record not found")
    return found


@router.get("/types")
def list_types(ctx: Context = Depends(require_member)):
    return _types(ctx.organization_id)


def _save_type(ctx: Context, type_id: UUID | None, body: TypeIn) -> dict:
    saved = _rpc("fn_save_project_type", {"p_organization_id": ctx.organization_id,
                                          "p_type_id": str(type_id) if type_id else None, "p_name": body.name,
                                          "p_is_active": body.is_active, "p_phases": body.phases,
                                          "p_actor": ctx.user_id})
    return _one(_types(ctx.organization_id), saved)


@router.post("/types", status_code=201)
def add_type(body: TypeIn, ctx: Context = Depends(require_permission(SETUP))):
    return _save_type(ctx, None, body)


@router.put("/types/{type_id}")
def update_type(type_id: UUID, body: TypeIn, ctx: Context = Depends(require_permission(SETUP))):
    """Changing the starter phases affects new projects only."""
    return _save_type(ctx, type_id, body)


@router.delete("/types/{type_id}", status_code=204)
def delete_type(type_id: UUID, ctx: Context = Depends(require_permission(SETUP))):
    _rpc("fn_delete_project_type", {"p_organization_id": ctx.organization_id, "p_type_id": str(type_id),
                                    "p_actor": ctx.user_id})


@router.get("/roles")
def list_roles(ctx: Context = Depends(require_member)):
    return _roles(ctx.organization_id)


def _save_role(ctx: Context, role_id: UUID | None, body: RoleIn) -> dict:
    saved = _rpc("fn_save_project_role", {"p_organization_id": ctx.organization_id,
                                          "p_role_id": str(role_id) if role_id else None, "p_name": body.name,
                                          "p_manages_project": body.manages_project, "p_is_active": body.is_active,
                                          "p_actor": ctx.user_id})
    return _one(_roles(ctx.organization_id), saved)


@router.post("/roles", status_code=201)
def add_role(body: RoleIn, ctx: Context = Depends(require_permission(SETUP))):
    return _save_role(ctx, None, body)


@router.put("/roles/{role_id}")
def update_role(role_id: UUID, body: RoleIn, ctx: Context = Depends(require_permission(SETUP))):
    return _save_role(ctx, role_id, body)


@router.delete("/roles/{role_id}", status_code=204)
def delete_role(role_id: UUID, ctx: Context = Depends(require_permission(SETUP))):
    _rpc("fn_delete_project_role", {"p_organization_id": ctx.organization_id, "p_role_id": str(role_id),
                                    "p_actor": ctx.user_id})


@router.put("/order", status_code=204)
def reorder(body: OrderIn, ctx: Context = Depends(require_permission(SETUP))):
    _rpc("fn_reorder_project_setup", {"p_organization_id": ctx.organization_id,
                                      "p_types": [str(i) for i in body.types] if body.types is not None else None,
                                      "p_roles": [str(i) for i in body.roles] if body.roles is not None else None,
                                      "p_actor": ctx.user_id})
