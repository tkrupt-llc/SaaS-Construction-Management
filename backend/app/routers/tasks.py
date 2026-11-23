from uuid import UUID

from fastapi import APIRouter, Depends, Response
from postgrest.exceptions import APIError

from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_member, require_visible_project
from ..schemas.tasks import TaskIn

# Task 7.9: project tasks and the schedule baseline. Whoever can edit the project
# changes them (checked in the database functions); the team reads them.
router = APIRouter(tags=["tasks"])


def _rpc(name: str, params: dict):
    try:
        return get_service_client().rpc(name, params).execute().data
    except APIError as exc:
        raise db_error(exc) from exc


def _params(ctx: Context, project_id: UUID, **extra) -> dict:
    return {"p_organization_id": ctx.organization_id, "p_project_id": str(project_id), **extra, "p_actor": ctx.user_id}


def _schedule(ctx: Context, project_id: UUID) -> dict:
    return _rpc("fn_project_schedule", _params(ctx, project_id))


@router.get("/projects/{project_id}/tasks")
def list_tasks(project_id: UUID, ctx: Context = Depends(require_member)):
    """The project's tasks with the state of its schedule baseline."""
    require_visible_project(ctx, project_id)
    return _schedule(ctx, project_id)


@router.post("/projects/{project_id}/tasks", status_code=201)
def add_task(project_id: UUID, body: TaskIn, ctx: Context = Depends(require_member)):
    _rpc("fn_save_task", _params(ctx, project_id, p_task_id=None, p_changes=body.model_dump(mode="json", exclude_unset=True)))
    return _schedule(ctx, project_id)


@router.patch("/projects/{project_id}/tasks/{task_id}")
def update_task(project_id: UUID, task_id: UUID, body: TaskIn, ctx: Context = Depends(require_member)):
    _rpc("fn_save_task", _params(ctx, project_id, p_task_id=str(task_id),
                                 p_changes=body.model_dump(mode="json", exclude_unset=True)))
    return _schedule(ctx, project_id)


@router.delete("/projects/{project_id}/tasks/{task_id}", status_code=204)
def delete_task(project_id: UUID, task_id: UUID, ctx: Context = Depends(require_member)):
    _rpc("fn_delete_task", _params(ctx, project_id, p_task_id=str(task_id)))
    return Response(status_code=204)


@router.post("/projects/{project_id}/schedule/submit")
def submit_schedule(project_id: UUID, ctx: Context = Depends(require_member)):
    """Send the schedule for approval as the baseline. Decisions use the approval routes."""
    _rpc("fn_submit_schedule", _params(ctx, project_id))
    return _schedule(ctx, project_id)
