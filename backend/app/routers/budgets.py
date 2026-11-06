from uuid import UUID

from fastapi import APIRouter, Depends, Response
from postgrest.exceptions import APIError

from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_member, require_visible_project
from ..schemas.budgets import BudgetLinesIn, BudgetLineUpdate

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


@router.post("/projects/{project_id}/budget/submit")
def submit_budget(project_id: UUID, ctx: Context = Depends(require_member)):
    """Send the draft for approval. The decision uses the usual approval routes."""
    run_id = _rpc("fn_submit_budget", _params(ctx, project_id))
    return {"run_id": run_id, **_detail(ctx, project_id)}


@router.get("/budget-health")
def budget_health(ctx: Context = Depends(require_member)):
    """Approved budgets on the projects the caller can see."""
    return _rpc("fn_budget_health", {"p_organization_id": ctx.organization_id, "p_actor": ctx.user_id})
