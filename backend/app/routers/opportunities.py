"""Phase 6: opportunities and feasibility. An opportunity carries a base case and named
scenarios; the go / no-go decision runs through the approval engine, and an approved
opportunity converts into a project with a draft budget."""
from datetime import date
from typing import Any, Literal
from uuid import UUID

from fastapi import APIRouter, Depends
from pydantic import BaseModel, Field

from ..context import Context
from ..permissions import require_member
from .bids import _rpc

router = APIRouter(prefix="/opportunities", tags=["opportunities"])

ScenarioKind = Literal["best", "worst", "delayed_construction", "higher_material_cost", "lower_selling_price",
                       "higher_interest_rate", "lower_occupancy", "custom"]


class OpportunityIn(BaseModel):
    name: str = Field(min_length=1, max_length=255)
    opportunity_type: str
    location: str | None = None
    land_area: float | None = Field(default=None, ge=0)
    land_area_unit: Literal["sqft", "sqm", "acre", "hectare"] | None = None
    gross_floor_area_sqft: float | None = Field(default=None, ge=0)
    proposed_development_type: str | None = None
    estimated_units: int | None = Field(default=None, ge=0)
    expected_duration_months: int | None = Field(default=None, ge=1, le=240)
    source: str | None = None
    expected_decision_date: str | None = None
    owner_id: UUID | None = None
    notes: str | None = None


class ScenarioIn(BaseModel):
    kind: ScenarioKind = "custom"
    name: str | None = Field(default=None, max_length=255)


class ContactIn(BaseModel):
    name: str = Field(min_length=1, max_length=200)
    company: str | None = Field(default=None, max_length=200)
    role: str | None = Field(default=None, max_length=100)
    email: str | None = Field(default=None, max_length=255)
    phone: str | None = Field(default=None, max_length=50)


class ActivityIn(BaseModel):
    kind: Literal["call", "meeting", "email", "site_visit", "note"] = "note"
    body: str = Field(min_length=1, max_length=5000)
    happened_on: date | None = None


class NextStepIn(BaseModel):
    """Both empty clears it; done logs the current one as done first."""
    next_step: str | None = Field(default=None, max_length=200)
    next_step_on: date | None = None
    done: bool = False


def _detail(ctx: Context, opportunity_id: UUID) -> dict:
    return _rpc("fn_opportunity_detail", {"p_organization_id": ctx.organization_id,
                                          "p_opportunity_id": str(opportunity_id), "p_actor": ctx.user_id})


@router.get("")
def list_opportunities(ctx: Context = Depends(require_member)):
    return _rpc("fn_opportunities", {"p_organization_id": ctx.organization_id, "p_actor": ctx.user_id})


@router.post("", status_code=201)
def create_opportunity(body: OpportunityIn, ctx: Context = Depends(require_member)):
    new_id = _rpc("fn_create_opportunity", {"p_organization_id": ctx.organization_id, "p_actor": ctx.user_id,
                                             "p_details": body.model_dump(mode="json", exclude_none=True)})
    return _detail(ctx, new_id)


@router.get("/{opportunity_id}")
def opportunity_detail(opportunity_id: UUID, ctx: Context = Depends(require_member)):
    return _detail(ctx, opportunity_id)


@router.patch("/{opportunity_id}")
def update_opportunity(opportunity_id: UUID, changes: dict[str, Any], ctx: Context = Depends(require_member)):
    _rpc("fn_update_opportunity", {"p_organization_id": ctx.organization_id, "p_opportunity_id": str(opportunity_id),
                                   "p_actor": ctx.user_id, "p_changes": changes})
    return _detail(ctx, opportunity_id)


@router.post("/{opportunity_id}/scenarios", status_code=201)
def add_scenario(opportunity_id: UUID, body: ScenarioIn, ctx: Context = Depends(require_member)):
    _rpc("fn_add_feasibility_scenario", {"p_organization_id": ctx.organization_id,
                                         "p_opportunity_id": str(opportunity_id), "p_kind": body.kind,
                                         "p_name": body.name, "p_actor": ctx.user_id})
    return _detail(ctx, opportunity_id)


@router.patch("/{opportunity_id}/scenarios/{scenario_id}")
def update_scenario(opportunity_id: UUID, scenario_id: UUID, changes: dict[str, Any],
                    ctx: Context = Depends(require_member)):
    _rpc("fn_update_feasibility_scenario", {"p_organization_id": ctx.organization_id,
                                            "p_opportunity_id": str(opportunity_id),
                                            "p_scenario_id": str(scenario_id), "p_changes": changes,
                                            "p_actor": ctx.user_id})
    return _detail(ctx, opportunity_id)


@router.delete("/{opportunity_id}/scenarios/{scenario_id}")
def delete_scenario(opportunity_id: UUID, scenario_id: UUID, ctx: Context = Depends(require_member)):
    _rpc("fn_delete_feasibility_scenario", {"p_organization_id": ctx.organization_id,
                                            "p_opportunity_id": str(opportunity_id),
                                            "p_scenario_id": str(scenario_id), "p_actor": ctx.user_id})
    return _detail(ctx, opportunity_id)


@router.post("/{opportunity_id}/go-no-go")
def submit_go_no_go(opportunity_id: UUID, ctx: Context = Depends(require_member)):
    _rpc("fn_submit_go_no_go", {"p_organization_id": ctx.organization_id, "p_opportunity_id": str(opportunity_id),
                                "p_actor": ctx.user_id})
    return _detail(ctx, opportunity_id)


@router.post("/{opportunity_id}/convert")
def convert_opportunity(opportunity_id: UUID, ctx: Context = Depends(require_member)):
    rows = _rpc("fn_convert_opportunity", {"p_organization_id": ctx.organization_id,
                                           "p_opportunity_id": str(opportunity_id), "p_created_by": ctx.user_id})
    return {"project_id": rows[0]["id"], **_detail(ctx, opportunity_id)}


# --- The CRM side: contacts, activity and the next step -----------------------------------------------

def _crm(ctx: Context, opportunity_id: UUID, name: str, **params) -> dict:
    _rpc(name, {"p_organization_id": ctx.organization_id, "p_opportunity_id": str(opportunity_id),
                "p_actor": ctx.user_id, **params})
    return _detail(ctx, opportunity_id)


@router.post("/{opportunity_id}/contacts", status_code=201)
def add_contact(opportunity_id: UUID, body: ContactIn, ctx: Context = Depends(require_member)):
    return _crm(ctx, opportunity_id, "fn_save_opportunity_contact", p_contact_id=None, p_data=body.model_dump())


@router.put("/{opportunity_id}/contacts/{contact_id}")
def edit_contact(opportunity_id: UUID, contact_id: UUID, body: ContactIn, ctx: Context = Depends(require_member)):
    return _crm(ctx, opportunity_id, "fn_save_opportunity_contact", p_contact_id=str(contact_id), p_data=body.model_dump())


@router.delete("/{opportunity_id}/contacts/{contact_id}")
def delete_contact(opportunity_id: UUID, contact_id: UUID, ctx: Context = Depends(require_member)):
    return _crm(ctx, opportunity_id, "fn_delete_opportunity_contact", p_contact_id=str(contact_id))


@router.post("/{opportunity_id}/activities", status_code=201)
def log_activity(opportunity_id: UUID, body: ActivityIn, ctx: Context = Depends(require_member)):
    return _crm(ctx, opportunity_id, "fn_log_opportunity_activity", p_data=body.model_dump(mode="json"))


@router.delete("/{opportunity_id}/activities/{activity_id}")
def delete_activity(opportunity_id: UUID, activity_id: UUID, ctx: Context = Depends(require_member)):
    return _crm(ctx, opportunity_id, "fn_delete_opportunity_activity", p_activity_id=str(activity_id))


@router.put("/{opportunity_id}/next-step")
def set_next_step(opportunity_id: UUID, body: NextStepIn, ctx: Context = Depends(require_member)):
    return _crm(ctx, opportunity_id, "fn_set_opportunity_next_step", p_step=body.next_step,
                p_on=body.next_step_on.isoformat() if body.next_step_on else None, p_done=body.done)
