from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException
from postgrest.exceptions import APIError

from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_member, require_permission
from ..schemas.vendors import VendorIn

# Task 8.2: the company's vendors. Every member reads them; Manage vendors edits.
router = APIRouter(prefix="/vendors", tags=["vendors"])
MANAGE = "vendors.manage"


def _rpc(name: str, params: dict):
    try:
        return get_service_client().rpc(name, params).execute().data
    except APIError as exc:
        raise db_error(exc) from exc


def _rows(ctx: Context, vendor_id: str | None = None) -> list[dict]:
    return _rpc("fn_vendor_rows", {"p_organization_id": ctx.organization_id, "p_vendor_id": vendor_id})


def _save(ctx: Context, vendor_id: UUID | None, body: VendorIn) -> dict:
    saved = _rpc("fn_save_vendor", {
        "p_organization_id": ctx.organization_id, "p_vendor_id": str(vendor_id) if vendor_id else None,
        "p_data": body.model_dump(mode="json", exclude_unset=True), "p_actor": ctx.user_id})
    return _rows(ctx, saved)[0]


@router.get("")
def list_vendors(ctx: Context = Depends(require_member)):
    """Every vendor with its trades and contacts, by name."""
    return _rows(ctx)


@router.post("", status_code=201)
def create_vendor(body: VendorIn, ctx: Context = Depends(require_permission(MANAGE))):
    return _save(ctx, None, body)


@router.patch("/{vendor_id}")
def update_vendor(vendor_id: UUID, body: VendorIn, ctx: Context = Depends(require_permission(MANAGE))):
    return _save(ctx, vendor_id, body)


@router.get("/{vendor_id}/bids")
def vendor_bids(vendor_id: UUID, ctx: Context = Depends(require_member)):
    """The packages this vendor was invited to, on projects you can see."""
    if not (get_service_client().table("vendors").select("id").eq("id", str(vendor_id))
            .eq("organization_id", ctx.organization_id).is_("deleted_at", "null").execute().data):
        raise HTTPException(404, "Vendor not found")
    return _rpc("fn_vendor_bids", {"p_organization_id": ctx.organization_id, "p_vendor_id": str(vendor_id), "p_actor": ctx.user_id})
