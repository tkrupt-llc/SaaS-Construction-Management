from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Response
from postgrest.exceptions import APIError

from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_member, require_visible_project
from ..schemas.project_cost_codes import HiddenCodesIn, WbsItemIn, WbsItemUpdate, WbsOrderIn
from .cost_codes import cost_code_rows

# Task 7.2: a project's view of the company cost codes (which it hides) and its
# own work breakdown. The team reads them (404 for anyone who cannot see the
# project); changes need someone who can edit the project, checked in the
# database functions.
router = APIRouter(prefix="/projects/{project_id}", tags=["projects"])


def _rpc(name: str, params: dict):
    try:
        return get_service_client().rpc(name, params).execute().data
    except APIError as exc:
        raise db_error(exc) from exc


def _project_codes(ctx: Context, project_id: str) -> list[dict]:
    """The company codes, each marked hidden when it or an ancestor is hidden on this project."""
    rows = cost_code_rows(ctx.organization_id)
    hidden = {r["cost_code_id"] for r in get_service_client().table("project_hidden_cost_codes")
              .select("cost_code_id").eq("project_id", project_id).execute().data}
    parent_of = {r["id"]: r["parent_id"] for r in rows}

    def hidden_above(code_id):
        while code_id:
            if code_id in hidden:
                return True
            code_id = parent_of.get(code_id)
        return False

    return [{**r, "hidden": hidden_above(r["id"]), "hidden_directly": r["id"] in hidden} for r in rows]


def _wbs(ctx: Context, project_id: str) -> list[dict]:
    return _rpc("fn_wbs_rows", {"p_organization_id": ctx.organization_id, "p_project_id": project_id})


def _wbs_item(ctx: Context, project_id: str, item_id: str) -> dict:
    found = next((w for w in _wbs(ctx, project_id) if w["id"] == item_id), None)
    if found is None:
        raise HTTPException(404, "Item not found")
    return found


@router.get("/cost-codes")
def project_cost_codes(project_id: UUID, ctx: Context = Depends(require_member)):
    require_visible_project(ctx, project_id)
    return _project_codes(ctx, str(project_id))


@router.put("/cost-codes/hidden")
def set_hidden_cost_codes(project_id: UUID, body: HiddenCodesIn, ctx: Context = Depends(require_member)):
    """Replace the company codes this project hides (hiding a code hides its sub-codes)."""
    _rpc("fn_set_project_hidden_cost_codes", {
        "p_organization_id": ctx.organization_id, "p_project_id": str(project_id),
        "p_cost_code_ids": [str(i) for i in body.cost_code_ids], "p_actor": ctx.user_id})
    return _project_codes(ctx, str(project_id))


@router.get("/wbs")
def list_wbs(project_id: UUID, ctx: Context = Depends(require_member)):
    """The project's work breakdown in tree order."""
    require_visible_project(ctx, project_id)
    return _wbs(ctx, str(project_id))


def _save_item(ctx: Context, project_id: str, item_id: str | None, code, name: str, parent_id, is_active: bool):
    saved = _rpc("fn_save_wbs_item", {
        "p_organization_id": ctx.organization_id, "p_project_id": project_id, "p_item_id": item_id,
        "p_code": code, "p_name": name, "p_parent_id": str(parent_id) if parent_id else None,
        "p_is_active": is_active, "p_actor": ctx.user_id})[0]
    return _wbs_item(ctx, project_id, saved["id"])


@router.post("/wbs", status_code=201)
def create_wbs_item(project_id: UUID, body: WbsItemIn, ctx: Context = Depends(require_member)):
    return _save_item(ctx, str(project_id), None, body.code, body.name, body.parent_id, body.is_active)


@router.patch("/wbs/{item_id}")
def update_wbs_item(project_id: UUID, item_id: UUID, body: WbsItemUpdate, ctx: Context = Depends(require_member)):
    require_visible_project(ctx, project_id)
    current = _wbs_item(ctx, str(project_id), str(item_id))
    sent = body.model_fields_set
    return _save_item(ctx, str(project_id), current["id"],
                      body.code if "code" in sent else current["code"],
                      body.name if "name" in sent else current["name"],
                      body.parent_id if "parent_id" in sent else current["parent_id"],
                      body.is_active if "is_active" in sent else current["is_active"])


@router.delete("/wbs/{item_id}", status_code=204)
def delete_wbs_item(project_id: UUID, item_id: UUID, ctx: Context = Depends(require_member)):
    _rpc("fn_delete_wbs_item", {"p_organization_id": ctx.organization_id, "p_project_id": str(project_id),
                                "p_item_id": str(item_id), "p_actor": ctx.user_id})
    return Response(status_code=204)


@router.put("/wbs/order")
def reorder_wbs(project_id: UUID, body: WbsOrderIn, ctx: Context = Depends(require_member)):
    """Save the order of one parent's sub-items (parent_id null = the top level)."""
    _rpc("fn_reorder_wbs", {"p_organization_id": ctx.organization_id, "p_project_id": str(project_id),
                            "p_parent_id": str(body.parent_id) if body.parent_id else None,
                            "p_ids": [str(i) for i in body.ids], "p_actor": ctx.user_id})
    return _wbs(ctx, str(project_id))
