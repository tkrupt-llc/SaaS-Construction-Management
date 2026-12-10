"""The funding plan (System Flow doc step 3): where a project's money comes from, when it
arrives, and its cash month by month."""
from datetime import date
from typing import Annotated, Literal
from uuid import UUID

from fastapi import APIRouter, Depends
from pydantic import AfterValidator, BaseModel, Field, StringConstraints

from ..context import Context
from ..permissions import require_member
from .bids import _params, _rpc

router = APIRouter(prefix="/projects/{project_id}/funding", tags=["funding"])


def _first_of_month(value: date) -> date:
    if not 2000 <= value.year <= 2100:
        raise ValueError("Choose a month between 2000 and 2100")
    return value.replace(day=1)


Month = Annotated[date, AfterValidator(_first_of_month)]
Name = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=200)]


class SourceIn(BaseModel):
    source_type: Literal["sponsor_equity", "investor_equity", "bank_loan", "construction_financing", "mezzanine",
                         "presales", "government_incentive", "joint_venture"]
    name: Name
    amount: float = Field(ge=0, lt=1e13)
    interest_rate_pct: float | None = Field(default=None, ge=0, le=100)
    status: Literal["proposed", "committed", "closed"] = "proposed"
    notes: str | None = Field(default=None, max_length=2000)


class DrawIn(BaseModel):
    source_id: UUID
    month: Month
    amount: float = Field(ge=0.01, lt=1e13)
    received: bool = False
    phase_id: UUID | None = None
    notes: str | None = Field(default=None, max_length=2000)


class EntryIn(BaseModel):
    category: Literal["sales_income", "rental_income", "other_income", "expenditure", "debt_repayment"]
    month: Month
    amount: float = Field(ge=0.01, lt=1e13)
    done: bool = False
    description: str | None = Field(default=None, max_length=2000)


def _funding(ctx: Context, project_id: UUID) -> dict:
    return _rpc("fn_project_funding", _params(ctx, project_id))


def _save(ctx: Context, project_id: UUID, function: str, key: str, row_id: UUID | None, body: BaseModel) -> dict:
    _rpc(function, _params(ctx, project_id, **{key: str(row_id) if row_id else None}, p_data=body.model_dump(mode="json")))
    return _funding(ctx, project_id)


def _delete(ctx: Context, project_id: UUID, function: str, key: str, row_id: UUID) -> dict:
    _rpc(function, _params(ctx, project_id, **{key: str(row_id)}))
    return _funding(ctx, project_id)


@router.get("")
def project_funding(project_id: UUID, ctx: Context = Depends(require_member)):
    return _funding(ctx, project_id)


@router.post("/sources", status_code=201)
def add_source(project_id: UUID, body: SourceIn, ctx: Context = Depends(require_member)):
    return _save(ctx, project_id, "fn_save_funding_source", "p_source_id", None, body)


@router.put("/sources/{source_id}")
def update_source(project_id: UUID, source_id: UUID, body: SourceIn, ctx: Context = Depends(require_member)):
    return _save(ctx, project_id, "fn_save_funding_source", "p_source_id", source_id, body)


@router.delete("/sources/{source_id}")
def delete_source(project_id: UUID, source_id: UUID, ctx: Context = Depends(require_member)):
    return _delete(ctx, project_id, "fn_delete_funding_source", "p_source_id", source_id)


@router.post("/draws", status_code=201)
def add_draw(project_id: UUID, body: DrawIn, ctx: Context = Depends(require_member)):
    return _save(ctx, project_id, "fn_save_funding_draw", "p_draw_id", None, body)


@router.put("/draws/{draw_id}")
def update_draw(project_id: UUID, draw_id: UUID, body: DrawIn, ctx: Context = Depends(require_member)):
    return _save(ctx, project_id, "fn_save_funding_draw", "p_draw_id", draw_id, body)


@router.delete("/draws/{draw_id}")
def delete_draw(project_id: UUID, draw_id: UUID, ctx: Context = Depends(require_member)):
    return _delete(ctx, project_id, "fn_delete_funding_draw", "p_draw_id", draw_id)


@router.post("/entries", status_code=201)
def add_entry(project_id: UUID, body: EntryIn, ctx: Context = Depends(require_member)):
    return _save(ctx, project_id, "fn_save_cash_entry", "p_entry_id", None, body)


@router.put("/entries/{entry_id}")
def update_entry(project_id: UUID, entry_id: UUID, body: EntryIn, ctx: Context = Depends(require_member)):
    return _save(ctx, project_id, "fn_save_cash_entry", "p_entry_id", entry_id, body)


@router.delete("/entries/{entry_id}")
def delete_entry(project_id: UUID, entry_id: UUID, ctx: Context = Depends(require_member)):
    return _delete(ctx, project_id, "fn_delete_cash_entry", "p_entry_id", entry_id)
