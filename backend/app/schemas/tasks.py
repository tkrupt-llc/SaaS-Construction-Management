from datetime import date
from uuid import UUID

from pydantic import BaseModel, Field


class TaskIn(BaseModel):
    """On an update, only the fields sent change."""
    name: str | None = Field(default=None, max_length=255)
    description: str | None = Field(default=None, max_length=2000)
    phase_id: UUID | None = None
    wbs_item_id: UUID | None = None
    cost_code_id: UUID | None = None
    responsible_user_id: UUID | None = None
    start_date: date | None = None
    end_date: date | None = None
