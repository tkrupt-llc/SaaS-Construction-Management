from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Response
from postgrest.exceptions import APIError
from pydantic import BaseModel, Field

from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_member, require_permission

# Task 8.1: the starter trades every company has, and the company's own.
router = APIRouter(prefix="/trades", tags=["trades"])
MANAGE = "vendors.manage"


class TradeIn(BaseModel):
    name: str = Field(min_length=1, max_length=100)
    is_active: bool = True


class TradeUpdate(BaseModel):
    name: str | None = Field(default=None, min_length=1, max_length=100)
    is_active: bool | None = None


def _rpc(name: str, params: dict):
    try:
        return get_service_client().rpc(name, params).execute().data
    except APIError as exc:
        raise db_error(exc) from exc


def _rows(ctx: Context) -> list[dict]:
    return _rpc("fn_trade_rows", {"p_organization_id": ctx.organization_id})


def _row(ctx: Context, trade_id: str) -> dict:
    found = next((t for t in _rows(ctx) if t["id"] == trade_id), None)
    if not found:
        raise HTTPException(404, "Trade not found")
    return found


def _save(ctx: Context, trade_id: str | None, name: str, is_active: bool) -> dict:
    saved = _rpc("fn_save_trade", {"p_organization_id": ctx.organization_id, "p_trade_id": trade_id, "p_name": name,
                                   "p_is_active": is_active, "p_actor": ctx.user_id})
    return _row(ctx, saved)


@router.get("")
def list_trades(ctx: Context = Depends(require_member)):
    return _rows(ctx)


@router.post("", status_code=201)
def create_trade(body: TradeIn, ctx: Context = Depends(require_permission(MANAGE))):
    return _save(ctx, None, body.name, body.is_active)


@router.patch("/{trade_id}")
def update_trade(trade_id: UUID, body: TradeUpdate, ctx: Context = Depends(require_permission(MANAGE))):
    current = _row(ctx, str(trade_id))
    return _save(ctx, current["id"], current["name"] if body.name is None else body.name,
                 current["is_active"] if body.is_active is None else body.is_active)


@router.delete("/{trade_id}", status_code=204)
def delete_trade(trade_id: UUID, ctx: Context = Depends(require_permission(MANAGE))):
    _rpc("fn_delete_trade", {"p_organization_id": ctx.organization_id, "p_trade_id": str(trade_id),
                             "p_actor": ctx.user_id})
    return Response(status_code=204)
