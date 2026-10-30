from datetime import date
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException
from postgrest.exceptions import APIError

from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_member
from ..schemas.approvals import DelegationIn

# Phase 4: time away. While someone is away, the colleague they name approves
# for them (see fn_step_acting_for). Members manage their own; those who manage
# approvals can manage anyone's.
router = APIRouter(prefix="/approvals/delegations", tags=["approvals"])

FIELDS = "id,user_id,delegate_user_id,starts_on,ends_on"


def _rpc(name: str, params: dict) -> list[dict]:
    try:
        return get_service_client().rpc(name, params).execute().data
    except APIError as exc:
        raise db_error(exc) from exc


def _today(organization_id: str) -> date:
    return date.fromisoformat(get_service_client().rpc("fn_org_today", {"p_organization_id": organization_id}).execute().data)


def _rows(ctx: Context, rows: list[dict]) -> list[dict]:
    if not rows:
        return []
    ids = sorted({r["user_id"] for r in rows} | {r["delegate_user_id"] for r in rows})
    people = {u["id"]: u["full_name"] or u["email"] for u in
              get_service_client().table("users").select("id,email,full_name").in_("id", ids).execute().data}
    today = _today(ctx.organization_id).isoformat()
    return [{**{key: r[key] for key in FIELDS.split(",")},
             "user_name": people.get(r["user_id"], ""), "delegate_name": people.get(r["delegate_user_id"], ""),
             "active": r["starts_on"] <= today <= r["ends_on"]} for r in rows]


@router.get("")
def list_delegations(ctx: Context = Depends(require_member)):
    """Current and upcoming time away: the caller's own, or everyone's for those
    who manage approvals."""
    query = (get_service_client().table("approval_delegations").select(FIELDS)
             .eq("organization_id", ctx.organization_id).is_("cancelled_at", "null")
             .gte("ends_on", _today(ctx.organization_id).isoformat()))
    if not ctx.can("approvals.manage"):
        query = query.eq("user_id", ctx.user_id)
    return _rows(ctx, query.order("starts_on").execute().data)


@router.post("")
def create_delegation(body: DelegationIn, ctx: Context = Depends(require_member)):
    user_id = str(body.user_id) if body.user_id else ctx.user_id
    if user_id != ctx.user_id and not ctx.can("approvals.manage"):
        raise HTTPException(403, "This action needs the approvals.manage permission")
    row = _rpc("fn_save_delegation", {
        "p_organization_id": ctx.organization_id, "p_user_id": user_id,
        "p_delegate_user_id": str(body.delegate_user_id), "p_starts_on": body.starts_on.isoformat(),
        "p_ends_on": body.ends_on.isoformat(), "p_actor": ctx.user_id,
    })[0]
    return _rows(ctx, [row])[0]


@router.delete("/{delegation_id}", status_code=204)
def cancel_delegation(delegation_id: UUID, ctx: Context = Depends(require_member)):
    _rpc("fn_cancel_delegation", {"p_organization_id": ctx.organization_id,
                                  "p_delegation_id": str(delegation_id), "p_actor": ctx.user_id})
