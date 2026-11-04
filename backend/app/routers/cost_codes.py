from uuid import UUID

from fastapi import APIRouter, Depends, File, HTTPException, Response, UploadFile
from postgrest.exceptions import APIError

from .. import cost_code_files
from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_member, require_permission
from ..schemas.cost_codes import CostCodeIn, CostCodeUpdate, CostTypeIn, CostTypeOrder, CostTypeUpdate

# Task 7.2: the company's cost codes (one tree for every project) and cost types.
# Every member reads them; changing them needs Manage cost codes, checked again
# in the database functions.
router = APIRouter(tags=["cost codes"])

MANAGE = "cost_codes.manage"


def _rpc(name: str, params: dict):
    try:
        return get_service_client().rpc(name, params).execute().data
    except APIError as exc:
        raise db_error(exc) from exc


def cost_code_rows(organization_id: str) -> list[dict]:
    return _rpc("fn_cost_code_rows", {"p_organization_id": organization_id})


def _cost_code_row(ctx: Context, cost_code_id: str) -> dict:
    found = next((c for c in cost_code_rows(ctx.organization_id) if c["id"] == cost_code_id), None)
    if found is None:
        raise HTTPException(404, "Cost code not found")
    return found


def _cost_type_row(ctx: Context, cost_type_id: str) -> dict:
    found = next((t for t in _rpc("fn_cost_type_rows", {"p_organization_id": ctx.organization_id})
                  if t["id"] == cost_type_id), None)
    if found is None:
        raise HTTPException(404, "Cost type not found")
    return found


def _save_code(ctx: Context, cost_code_id: str | None, code: str, name: str, parent_id, is_active: bool) -> dict:
    saved = _rpc("fn_save_cost_code", {
        "p_organization_id": ctx.organization_id, "p_cost_code_id": cost_code_id, "p_code": code, "p_name": name,
        "p_parent_id": str(parent_id) if parent_id else None, "p_is_active": is_active, "p_actor": ctx.user_id,
    })[0]
    return _cost_code_row(ctx, saved["id"])


@router.get("/cost-codes")
def list_cost_codes(ctx: Context = Depends(require_member)):
    """The company's live cost codes in tree order (parent, then its children by code)."""
    return cost_code_rows(ctx.organization_id)


@router.post("/cost-codes", status_code=201)
def create_cost_code(body: CostCodeIn, ctx: Context = Depends(require_permission(MANAGE))):
    return _save_code(ctx, None, body.code, body.name, body.parent_id, body.is_active)


@router.patch("/cost-codes/{cost_code_id}")
def update_cost_code(cost_code_id: UUID, body: CostCodeUpdate, ctx: Context = Depends(require_permission(MANAGE))):
    current = _cost_code_row(ctx, str(cost_code_id))
    sent = body.model_fields_set
    return _save_code(ctx, current["id"],
                      body.code if "code" in sent else current["code"],
                      body.name if "name" in sent else current["name"],
                      body.parent_id if "parent_id" in sent else current["parent_id"],
                      body.is_active if "is_active" in sent else current["is_active"])


@router.delete("/cost-codes/{cost_code_id}", status_code=204)
def delete_cost_code(cost_code_id: UUID, ctx: Context = Depends(require_permission(MANAGE))):
    _rpc("fn_delete_cost_code", {"p_organization_id": ctx.organization_id, "p_cost_code_id": str(cost_code_id),
                                 "p_actor": ctx.user_id})
    return Response(status_code=204)


@router.get("/cost-types")
def list_cost_types(ctx: Context = Depends(require_member)):
    return _rpc("fn_cost_type_rows", {"p_organization_id": ctx.organization_id})


def _save_type(ctx: Context, cost_type_id: str | None, code: str, name: str, is_active: bool) -> dict:
    saved = _rpc("fn_save_cost_type", {
        "p_organization_id": ctx.organization_id, "p_cost_type_id": cost_type_id, "p_code": code, "p_name": name,
        "p_is_active": is_active, "p_actor": ctx.user_id,
    })[0]
    return _cost_type_row(ctx, saved["id"])


@router.post("/cost-types", status_code=201)
def create_cost_type(body: CostTypeIn, ctx: Context = Depends(require_permission(MANAGE))):
    return _save_type(ctx, None, body.code, body.name, body.is_active)


@router.patch("/cost-types/{cost_type_id}")
def update_cost_type(cost_type_id: UUID, body: CostTypeUpdate, ctx: Context = Depends(require_permission(MANAGE))):
    current = _cost_type_row(ctx, str(cost_type_id))
    sent = body.model_fields_set
    return _save_type(ctx, current["id"],
                      body.code if "code" in sent else current["code"],
                      body.name if "name" in sent else current["name"],
                      body.is_active if "is_active" in sent else current["is_active"])


@router.delete("/cost-types/{cost_type_id}", status_code=204)
def delete_cost_type(cost_type_id: UUID, ctx: Context = Depends(require_permission(MANAGE))):
    _rpc("fn_delete_cost_type", {"p_organization_id": ctx.organization_id, "p_cost_type_id": str(cost_type_id),
                                 "p_actor": ctx.user_id})
    return Response(status_code=204)


@router.put("/cost-types/order")
def reorder_cost_types(body: CostTypeOrder, ctx: Context = Depends(require_permission(MANAGE))):
    _rpc("fn_reorder_cost_types", {"p_organization_id": ctx.organization_id, "p_ids": [str(i) for i in body.ids],
                                   "p_actor": ctx.user_id})
    return _rpc("fn_cost_type_rows", {"p_organization_id": ctx.organization_id})


# ---------------------------------------------------------------------------
# Import and export (one spreadsheet layout: Code, Name, Parent code, Active)
# ---------------------------------------------------------------------------

XLSX = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"


def _workbook(ctx: Context, filename: str) -> Response:
    rows = cost_code_rows(ctx.organization_id)
    code_of = {r["id"]: r["code"] for r in rows}
    data = cost_code_files.build_workbook([{**r, "parent_code": code_of.get(r["parent_id"])} for r in rows])
    return Response(data, media_type=XLSX, headers={"Content-Disposition": f'attachment; filename="{filename}"'})


@router.get("/cost-codes/export")
def export_cost_codes(ctx: Context = Depends(require_permission(MANAGE))):
    return _workbook(ctx, "cost-codes.xlsx")


@router.get("/cost-codes/import/template")
def import_template(ctx: Context = Depends(require_permission(MANAGE))):
    """The import layout, filled with the company's current codes."""
    return _workbook(ctx, "cost-codes-template.xlsx")


async def _import(ctx: Context, file: UploadFile, dry_run: bool) -> dict:
    data = await file.read(cost_code_files.MAX_BYTES + 1)
    try:
        rows = cost_code_files.read_rows(file.filename or "", data)
    except ValueError as exc:
        raise HTTPException(422, str(exc)) from exc
    # One JSON value {rows, added, updated, errors}: never cut short by PostgREST's row cap.
    return _rpc("fn_import_cost_codes", {"p_organization_id": ctx.organization_id, "p_rows": rows,
                                         "p_dry_run": dry_run, "p_actor": ctx.user_id})


@router.post("/cost-codes/import/preview")
async def preview_import(file: UploadFile = File(...), ctx: Context = Depends(require_permission(MANAGE))):
    """What importing the file would do, row by row. Changes nothing."""
    return await _import(ctx, file, dry_run=True)


@router.post("/cost-codes/import")
async def import_cost_codes(file: UploadFile = File(...), ctx: Context = Depends(require_permission(MANAGE))):
    """Apply the file: every row, or none when any row has an error (422, with the rows)."""
    result = await _import(ctx, file, dry_run=False)
    if result["errors"]:
        raise HTTPException(422, result)
    return result
