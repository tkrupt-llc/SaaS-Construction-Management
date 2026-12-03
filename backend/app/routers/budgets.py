from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Response
from postgrest.exceptions import APIError

from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_member, require_visible_project
from ..schemas.budgets import (BudgetChangeIn, BudgetForecastIn, BudgetLineContingencyIn, BudgetLinesIn, BudgetSnapshotIn,
                               BudgetLineUpdate)

# Task 7.5: project budgets. Whoever can edit the project builds and submits a
# draft (checked in the database functions); the team reads it once approved.
router = APIRouter(tags=["budgets"])


def _rpc(name: str, params: dict):
    try:
        return get_service_client().rpc(name, params).execute().data
    except APIError as exc:
        raise db_error(exc) from exc


def _params(ctx: Context, project_id: UUID, **extra) -> dict:
    return {"p_organization_id": ctx.organization_id, "p_project_id": str(project_id), **extra, "p_actor": ctx.user_id}


def _detail(ctx: Context, project_id: UUID) -> dict:
    return _rpc("fn_budget_detail", _params(ctx, project_id))


@router.get("/projects/{project_id}/budget")
def get_budget(project_id: UUID, ctx: Context = Depends(require_member)):
    """The budget with its lines and totals. Budget is null when none was started, or
    when it is a draft and the caller cannot edit the project."""
    require_visible_project(ctx, project_id)
    return _detail(ctx, project_id)


@router.post("/projects/{project_id}/budget", status_code=201)
def start_budget(project_id: UUID, ctx: Context = Depends(require_member)):
    _rpc("fn_start_budget", _params(ctx, project_id))
    return _detail(ctx, project_id)


@router.post("/projects/{project_id}/budget/lines", status_code=201)
def add_budget_lines(project_id: UUID, body: BudgetLinesIn, ctx: Context = Depends(require_member)):
    """Add every line, or none."""
    _rpc("fn_add_budget_lines", _params(ctx, project_id, p_lines=body.model_dump(mode="json")["lines"]))
    return _detail(ctx, project_id)


@router.patch("/projects/{project_id}/budget/lines/{line_id}")
def update_budget_line(project_id: UUID, line_id: UUID, body: BudgetLineUpdate, ctx: Context = Depends(require_member)):
    _rpc("fn_update_budget_line", _params(ctx, project_id, p_line_id=str(line_id),
                                          p_changes=body.model_dump(mode="json", exclude_unset=True)))
    return _detail(ctx, project_id)


@router.delete("/projects/{project_id}/budget/lines/{line_id}", status_code=204)
def delete_budget_line(project_id: UUID, line_id: UUID, ctx: Context = Depends(require_member)):
    _rpc("fn_delete_budget_line", _params(ctx, project_id, p_line_id=str(line_id)))
    return Response(status_code=204)


@router.put("/projects/{project_id}/budget/lines/{line_id}/forecast")
def set_budget_forecast(project_id: UUID, line_id: UUID, body: BudgetForecastIn, ctx: Context = Depends(require_member)):
    """Set the expected remaining cost on a line of an approved budget, or clear it."""
    _rpc("fn_set_budget_forecast", _params(ctx, project_id, p_line_id=str(line_id),
                                           p_amount=None if body.amount is None else str(body.amount), p_note=body.note))
    return _detail(ctx, project_id)


@router.get("/projects/{project_id}/budget/lines/{line_id}/history")
def budget_line_history(project_id: UUID, line_id: UUID, ctx: Context = Depends(require_member)):
    """The line's original amount, approved changes and forecast entries, oldest first."""
    require_visible_project(ctx, project_id)
    return _rpc("fn_budget_line_history", _params(ctx, project_id, p_line_id=str(line_id)))


@router.get("/projects/{project_id}/budget/ledger")
def budget_ledger(project_id: UUID, ctx: Context = Depends(require_member)):
    """Every movement of the approved budget, oldest first; empty while it is a draft."""
    require_visible_project(ctx, project_id)
    return _rpc("fn_budget_ledger", {"p_organization_id": ctx.organization_id, "p_project_id": str(project_id)})


@router.get("/projects/{project_id}/budget/by-package")
def budget_by_package(project_id: UUID, ctx: Context = Depends(require_member)):
    """Each bid package's budget, award, contract, committed and remaining, and the lines in no package."""
    return _rpc("fn_budget_by_package", {"p_organization_id": ctx.organization_id, "p_project_id": str(project_id),
                                         "p_actor": ctx.user_id})


def _snapshots(ctx: Context, project_id: UUID, snapshot_id: UUID | None = None) -> list:
    return _rpc("fn_budget_snapshots", {"p_organization_id": ctx.organization_id, "p_project_id": str(project_id),
                                        "p_snapshot_id": str(snapshot_id) if snapshot_id else None})


@router.get("/projects/{project_id}/budget/snapshots")
def list_budget_snapshots(project_id: UUID, ctx: Context = Depends(require_member)):
    """Saved copies of the approved budget, newest first, without their lines."""
    require_visible_project(ctx, project_id)
    return _snapshots(ctx, project_id)


@router.post("/projects/{project_id}/budget/snapshots", status_code=201)
def take_budget_snapshot(project_id: UUID, body: BudgetSnapshotIn, ctx: Context = Depends(require_member)):
    _rpc("fn_take_budget_snapshot", _params(ctx, project_id, p_name=body.name))
    return _snapshots(ctx, project_id)


@router.get("/projects/{project_id}/budget/snapshots/{snapshot_id}")
def get_budget_snapshot(project_id: UUID, snapshot_id: UUID, ctx: Context = Depends(require_member)):
    """One snapshot with its lines, to compare with the budget today."""
    require_visible_project(ctx, project_id)
    found = _snapshots(ctx, project_id, snapshot_id)
    if not found:
        raise HTTPException(404, "Snapshot not found")
    return found[0]


@router.put("/projects/{project_id}/budget/lines/{line_id}/contingency")
def set_budget_line_contingency(project_id: UUID, line_id: UUID, body: BudgetLineContingencyIn,
                                ctx: Context = Depends(require_member)):
    _rpc("fn_set_budget_line_contingency", _params(ctx, project_id, p_line_id=str(line_id),
                                                   p_is_contingency=body.is_contingency))
    return _detail(ctx, project_id)


def _changes(ctx: Context, project_id: UUID) -> list:
    rows = _rpc("fn_budget_changes", {"p_organization_id": ctx.organization_id, "p_project_id": str(project_id)})
    return [{**row, "mine": row["requested_by"] == ctx.user_id} for row in rows]


@router.get("/projects/{project_id}/budget/changes")
def list_budget_changes(project_id: UUID, ctx: Context = Depends(require_member)):
    """Change requests on this project's budget, newest first."""
    require_visible_project(ctx, project_id)
    return _changes(ctx, project_id)


@router.post("/projects/{project_id}/budget/changes", status_code=201)
def request_budget_change(project_id: UUID, body: BudgetChangeIn, ctx: Context = Depends(require_member)):
    """Ask for a change to the approved budget. Decisions use the usual approval routes."""
    _rpc("fn_request_budget_change", _params(
        ctx, project_id, p_to_line_id=str(body.to_line_id), p_funding=body.funding,
        p_from_line_id=str(body.from_line_id) if body.from_line_id else None, p_amount=str(body.amount),
        p_title=body.title, p_reason=body.reason, p_source=body.source, p_schedule_days=body.schedule_days))
    return _changes(ctx, project_id)


@router.post("/projects/{project_id}/budget/submit")
def submit_budget(project_id: UUID, ctx: Context = Depends(require_member)):
    """Send the draft for approval. The decision uses the usual approval routes."""
    run_id = _rpc("fn_submit_budget", _params(ctx, project_id))
    return {"run_id": run_id, **_detail(ctx, project_id)}


@router.get("/budget-health")
def budget_health(ctx: Context = Depends(require_member)):
    """Approved budgets on the projects the caller can see."""
    return _rpc("fn_budget_health", {"p_organization_id": ctx.organization_id, "p_actor": ctx.user_id})
