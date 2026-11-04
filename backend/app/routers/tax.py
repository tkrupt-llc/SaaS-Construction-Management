from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Response
from postgrest.exceptions import APIError

from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_member, require_permission, require_visible_project
from ..schemas.tax import ProjectTaxIn, TaxCodeIn, TaxCodeUpdate

# Task 7.3: the company's tax codes and each project's choice. Every member reads
# the list; changing it needs Manage organization, and a project's code needs
# someone who can edit the project, both checked in the database functions.
router = APIRouter(tags=["tax"])

MANAGE = "organization.manage"


def _rpc(name: str, params: dict):
    try:
        return get_service_client().rpc(name, params).execute().data
    except APIError as exc:
        raise db_error(exc) from exc


def _rows(ctx: Context) -> list[dict]:
    return _rpc("fn_tax_code_rows", {"p_organization_id": ctx.organization_id})


def _row(ctx: Context, tax_code_id: str) -> dict:
    found = next((t for t in _rows(ctx) if t["id"] == tax_code_id), None)
    if found is None:
        raise HTTPException(404, "Tax code not found")
    return found


def _save(ctx: Context, tax_code_id: str | None, name: str, rate, is_active: bool, is_default: bool) -> dict:
    saved = _rpc("fn_save_tax_code", {
        "p_organization_id": ctx.organization_id, "p_tax_code_id": tax_code_id, "p_name": name,
        "p_rate": float(rate), "p_is_active": is_active, "p_is_default": is_default, "p_actor": ctx.user_id})
    return _row(ctx, saved)


@router.get("/tax-codes")
def list_tax_codes(ctx: Context = Depends(require_member)):
    """The company's tax codes, the default first."""
    return _rows(ctx)


@router.post("/tax-codes", status_code=201)
def create_tax_code(body: TaxCodeIn, ctx: Context = Depends(require_permission(MANAGE))):
    return _save(ctx, None, body.name, body.rate, body.is_active, body.is_default)


@router.patch("/tax-codes/{tax_code_id}")
def update_tax_code(tax_code_id: UUID, body: TaxCodeUpdate, ctx: Context = Depends(require_permission(MANAGE))):
    current = _row(ctx, str(tax_code_id))
    sent = body.model_fields_set
    return _save(ctx, current["id"],
                 body.name if "name" in sent else current["name"],
                 body.rate if "rate" in sent else current["rate"],
                 body.is_active if "is_active" in sent else current["is_active"],
                 body.is_default if "is_default" in sent else current["is_default"])


@router.delete("/tax-codes/{tax_code_id}", status_code=204)
def delete_tax_code(tax_code_id: UUID, ctx: Context = Depends(require_permission(MANAGE))):
    _rpc("fn_delete_tax_code", {"p_organization_id": ctx.organization_id, "p_tax_code_id": str(tax_code_id),
                                "p_actor": ctx.user_id})
    return Response(status_code=204)


def _project_tax(ctx: Context, project_id: str) -> dict:
    return _rpc("fn_project_tax", {"p_organization_id": ctx.organization_id, "p_project_id": project_id})


@router.get("/projects/{project_id}/tax")
def project_tax(project_id: UUID, ctx: Context = Depends(require_member)):
    """The project's choice (null = the company default) and the code in effect."""
    require_visible_project(ctx, project_id)
    return _project_tax(ctx, str(project_id))


@router.put("/projects/{project_id}/tax")
def set_project_tax(project_id: UUID, body: ProjectTaxIn, ctx: Context = Depends(require_member)):
    _rpc("fn_set_project_tax_code", {
        "p_organization_id": ctx.organization_id, "p_project_id": str(project_id),
        "p_tax_code_id": str(body.tax_code_id) if body.tax_code_id else None, "p_actor": ctx.user_id})
    return _project_tax(ctx, str(project_id))
