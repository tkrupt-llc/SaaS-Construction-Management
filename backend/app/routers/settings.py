from typing import Any, Literal
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException
from postgrest.exceptions import APIError
from pydantic import BaseModel

from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_member, require_visible_project

router = APIRouter(prefix="/settings", tags=["settings"])

Level = Literal["organization", "project", "contract"]

DEFINITION_FIELDS = ("key,module,label,description,value_type,default_value,nullable,min_value,max_value,"
                     "choices,allowed_levels,edit_permission,sort_order")


class SettingUpdate(BaseModel):
    level: Level = "organization"
    project_id: UUID | None = None
    contract_id: UUID | None = None
    # Any JSON value; null is a value too ("no limit") where the setting allows it.
    value: Any = None


def effective_settings(organization_id: str, project_id: str | None = None,
                       contract_id: str | None = None) -> dict[str, dict]:
    """Every registered setting's effective value and the layer it comes from
    (contract, project, organization, plan or platform)."""
    rows = get_service_client().rpc("fn_effective_settings", {
        "p_organization_id": organization_id, "p_project_id": project_id, "p_contract_id": contract_id,
    }).execute().data
    return {row["setting_key"]: {"value": row["value"], "source": row["source"]} for row in rows}


def _check_scope(ctx: Context, project_id: UUID | None, contract_id: UUID | None) -> None:
    # Another organization's project or contract is simply not found, and so is
    # a project the caller cannot see.
    require_visible_project(ctx, project_id)
    if contract_id and not (get_service_client().table("contracts").select("id").eq("id", str(contract_id))
                            .eq("organization_id", ctx.organization_id).execute().data):
        raise HTTPException(404, "Record not found")


def _views(ctx: Context, project_id: UUID | None = None, contract_id: UUID | None = None) -> list[dict]:
    level: Level = "contract" if contract_id else "project" if project_id else "organization"
    definitions = (get_service_client().table("setting_definitions").select(DEFINITION_FIELDS)
                   .order("module").order("sort_order").execute().data)
    effective = effective_settings(ctx.organization_id, str(project_id) if project_id else None,
                                   str(contract_id) if contract_id else None)
    return [{
        **definition,
        "level": level,
        "value": effective[definition["key"]]["value"],
        "source": effective[definition["key"]]["source"],
        "can_edit": ctx.can(definition["edit_permission"]) and level in definition["allowed_levels"],
    } for definition in definitions]


@router.get("")
def list_settings(project_id: UUID | None = None, contract_id: UUID | None = None,
                  ctx: Context = Depends(require_member)):
    """The settings registry with each setting's effective value at the requested
    level (organization by default) and where that value comes from. Every member
    may read them; who may change each one is per setting (can_edit)."""
    _check_scope(ctx, project_id, contract_id)
    return _views(ctx, project_id, contract_id)


@router.put("/{key}")
def set_setting(key: str, body: SettingUpdate, ctx: Context = Depends(require_member)):
    """Set a value at one level. The setting's own edit permission, its allowed
    levels and its validation are checked in the database."""
    _check_scope(ctx, body.project_id, body.contract_id)
    try:
        get_service_client().rpc("fn_set_setting", {
            "p_organization_id": ctx.organization_id, "p_key": key, "p_level": body.level,
            "p_project_id": str(body.project_id) if body.project_id else None,
            "p_contract_id": str(body.contract_id) if body.contract_id else None,
            "p_value": body.value, "p_actor": ctx.user_id, "p_actor_aal": ctx.session.aal if ctx.session else None,
        }).execute()
    except APIError as exc:
        raise db_error(exc) from exc
    return next(view for view in _views(ctx, body.project_id, body.contract_id) if view["key"] == key)


@router.delete("/{key}")
def reset_setting(key: str, level: Level = "organization", project_id: UUID | None = None,
                  contract_id: UUID | None = None, ctx: Context = Depends(require_member)):
    """Remove the value at one level so the setting inherits from the level above."""
    _check_scope(ctx, project_id, contract_id)
    try:
        get_service_client().rpc("fn_reset_setting", {
            "p_organization_id": ctx.organization_id, "p_key": key, "p_level": level,
            "p_project_id": str(project_id) if project_id else None,
            "p_contract_id": str(contract_id) if contract_id else None, "p_actor": ctx.user_id,
        }).execute()
    except APIError as exc:
        raise db_error(exc) from exc
    return next(view for view in _views(ctx, project_id, contract_id) if view["key"] == key)
