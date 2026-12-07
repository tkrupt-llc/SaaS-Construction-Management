"""Task 10.3: closing a project. Its managers close it once every contract is closed or void;
the final account is then locked and the project becomes read-only."""
from datetime import date
from uuid import UUID

from fastapi import APIRouter, Depends
from pydantic import BaseModel, Field

from ..context import Context
from ..permissions import require_member
from .bids import _params, _rpc

router = APIRouter(prefix="/projects/{project_id}", tags=["closeout"])


class CloseIn(BaseModel):
    completion_date: date
    notes: str = Field(default="", max_length=4000)


def _closeout(ctx: Context, project_id: UUID) -> dict:
    return _rpc("fn_project_closeout", _params(ctx, project_id))


@router.get("/closeout")
def project_closeout(project_id: UUID, ctx: Context = Depends(require_member)):
    return _closeout(ctx, project_id)


@router.post("/close")
def close_project(project_id: UUID, body: CloseIn, ctx: Context = Depends(require_member)):
    _rpc("fn_close_project", _params(ctx, project_id, p_completion_date=body.completion_date.isoformat(), p_notes=body.notes))
    return _closeout(ctx, project_id)
