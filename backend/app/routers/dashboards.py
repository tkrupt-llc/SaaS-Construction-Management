"""Task 10.1: dashboards. One project's money and cash flow, the portfolio of every project the member
can see, and the organization's budget alert level."""
from decimal import Decimal
from uuid import UUID

from fastapi import APIRouter, Depends
from pydantic import BaseModel, Field

from ..context import Context
from ..permissions import require_member, require_permission
from .bids import _params, _rpc

router = APIRouter(tags=["dashboards"])


class AlertIn(BaseModel):
    percent: Decimal = Field(ge=0, le=100, max_digits=5, decimal_places=2)


@router.get("/projects/{project_id}/dashboard")
def project_dashboard(project_id: UUID, ctx: Context = Depends(require_member)):
    return _rpc("fn_project_dashboard", _params(ctx, project_id))


@router.get("/portfolio")
def portfolio(ctx: Context = Depends(require_member)):
    return _rpc("fn_portfolio", {"p_organization_id": ctx.organization_id, "p_actor": ctx.user_id})


@router.get("/my-open-items")
def my_open_items(ctx: Context = Depends(require_member)):
    """Home: bids closing, vendor documents expiring and late tasks waiting on this member, and the
    names of the projects they can see."""
    return _rpc("fn_my_open_items", {"p_organization_id": ctx.organization_id, "p_actor": ctx.user_id})


@router.put("/organizations/budget-alert")
def save_budget_alert(body: AlertIn, ctx: Context = Depends(require_permission("organization.manage"))):
    percent = _rpc("fn_save_budget_alert", {"p_organization_id": ctx.organization_id, "p_percent": str(body.percent),
                                            "p_actor": ctx.user_id})
    return {"percent": percent}
