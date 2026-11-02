from datetime import date
from typing import Literal
from uuid import UUID

from pydantic import BaseModel, Field

Status = Literal["planning", "active", "on_hold", "completed", "cancelled"]


class ProjectDetails(BaseModel):
    """The descriptive fields shared by create and update."""
    description: str | None = Field(default=None, max_length=5000)
    address: str | None = Field(default=None, max_length=500)
    city: str | None = Field(default=None, max_length=100)
    state: str | None = Field(default=None, max_length=50)
    zip_code: str | None = Field(default=None, max_length=20)
    client_name: str | None = Field(default=None, max_length=255)
    general_contractor_name: str | None = Field(default=None, max_length=255)
    construction_manager_name: str | None = Field(default=None, max_length=255)
    start_date: date | None = None
    estimated_end_date: date | None = None


DETAIL_KEYS = tuple(ProjectDetails.model_fields)


class ProjectCreate(ProjectDetails):
    name: str = Field(min_length=1, max_length=255)
    project_type_id: UUID
    status: Status = "planning"
    my_project_role_id: UUID | None = None   # the creator's own role on the project


class ProjectUpdate(ProjectDetails):
    """Only the fields sent change; a detail sent as null is cleared."""
    name: str | None = Field(default=None, min_length=1, max_length=255)
    status: Status | None = None
    current_phase_id: UUID | None = None


class TeamMemberSet(BaseModel):
    """The project roles the person holds on the project; replaces their set."""
    project_role_ids: list[UUID] = Field(default_factory=list, max_length=20)


class PhaseIn(BaseModel):
    id: UUID | None = None   # left out for a new phase
    name: str = Field(min_length=1, max_length=100)


class PhasesSave(BaseModel):
    """The project's phases in order; phases left out are deleted."""
    phases: list[PhaseIn] = Field(min_length=1, max_length=30)
